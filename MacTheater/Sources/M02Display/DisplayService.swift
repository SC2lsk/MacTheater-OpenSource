// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M02 · 文件: DisplayService.swift · 责任: 只读启动、隔离恢复、回读校验和链路事件
import ContractKit
import CoreKit
import Foundation

public enum DisplayError: Error, Equatable { case noExternalDisplay, invalidObservation, unsupportedMode, staleObservation, alreadyMonitoring }
public enum MTDisplayEvent: Sendable, Equatable {
    case attached(MTDisplayProfile), detached, modeChanged(MTDisplayProfile), headlessEntered, headlessExited
}

/// This boundary has no production writer. A future M14 integration needs separate authorization.
public struct DisplayRequest: Sendable, Equatable {
    public let displayId: UInt32, modeId: Int
    public let disableMirror: Bool
    public var modeKey: String { "display.mode.\(displayId)" }
}
public protocol IsolatedDisplayAdapter: Sendable {
    func request(_ desired: DisplayRequest) throws
    func readBack(displayId: UInt32) throws -> DisplayObservation
}

public struct DisplayRecoveryReport: Sendable {
    public let status: MTHealthStatus
    public let detail: String
    public let desired: DisplayRequest?
    /// Host first notification to verified readback (never projector power-on latency).
    public let verifiedAfter: Duration?
}

public actor DisplayService {
    public typealias Reader = @Sendable () async throws -> [DisplayObservation]
    private let read: Reader, adapter: (any IsolatedDisplayAdapter)?, overscan: @Sendable () -> Int
    private let clock = ContinuousClock()
    private var profile: MTDisplayProfile?, targetID: UInt32?, knownHeadless = false
    private var streams: [UUID: AsyncStream<MTDisplayEvent>.Continuation] = [:]
    public typealias Monitor = @Sendable (@escaping @MainActor @Sendable (MTEvent) async throws -> Void) async throws -> Void
    private var monitoring = false, version: UInt64 = 0
    public private(set) var report: DisplayRecoveryReport?

    public init(config: any ConfigClient) {
        self.read = { try await DisplayProbe.readRows(includeModes: true).map(DisplayObservation.init(row:)) }
        self.adapter = nil
        self.overscan = { config.value("m13.ui.overscanPct", default: 0) }
    }

    public init(read: @escaping Reader, adapter: (any IsolatedDisplayAdapter)? = nil, overscanPct: Int = 0) {
        self.read = read; self.adapter = adapter; self.overscan = { overscanPct }
    }

    deinit { for stream in streams.values { stream.finish() } }
    public func changes() -> AsyncStream<MTDisplayEvent> {
        let id = UUID(), pair = AsyncStream<MTDisplayEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        streams[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
        return pair.stream
    }
    private func remove(_ id: UUID) { streams[id] = nil }
    private func send(_ event: MTDisplayEvent) { for stream in streams.values { stream.yield(event) } }
    public func currentProfile() -> MTDisplayProfile? { profile }
    public func toPixels(_ rect: CGRect) -> CGRect { profile.map { GeometryResolver.toPixels(rect, profile: $0) } ?? .zero }

    /// The caller owns the task and cancels it to unregister. LinkMonitor owns the only
    /// 500ms window. Rescan once per stable event, with modes included for selection.
    public func runMonitor(_ watch: Monitor = { emit in try await LinkMonitor.watch(emit: emit) }) async throws {
        guard !monitoring else { throw DisplayError.alreadyMonitoring }
        monitoring = true; defer { monitoring = false }
        do {
            try await watch { [self] event in
                try Task.checkCancellation()
                let elapsed: Duration? = if case let .number(ms) = event.payload["callbackToReadbackMs"],
                                            ms.isFinite && ms >= 0 { .milliseconds(ms) } else { nil }
                await self.stableEvent(elapsed: elapsed)
            }
        } catch {
            if !Task.isCancelled { degraded("monitor failed: \(error)", nil) }; throw error
        }
    }
    private func stableEvent(elapsed: Duration?) async {
        _ = try? await refresh(manual: nil, since: elapsed.map { clock.now.advanced(by: .zero - $0) })
    }

    public func applyAutoProfile() async throws -> MTDisplayProfile { try await refresh(manual: nil, since: nil) }
    public func applyManual(width: Int, height: Int, refreshHz: Double) async throws {
        _ = try await refresh(manual: (width, height, refreshHz), since: nil)
        if report?.status != .ok { throw DisplayError.unsupportedMode }
    }

    private func refresh(manual: (Int, Int, Double)?, since start: ContinuousClock.Instant?) async throws -> MTDisplayProfile {
        version &+= 1; let token = version
        let displays: [DisplayObservation]
        do { displays = try await read() } catch {
            if token == version { degraded("enumeration failed: \(error)", nil) }; throw error
        }
        guard token == version else { throw DisplayError.staleObservation }
        guard var display = ModeSelector.target(in: displays) else {
            if targetID != nil { send(.detached) }; if !knownHeadless { send(.headlessEntered) }
            targetID = nil; knownHeadless = true; profile = nil; report = nil
            throw DisplayError.noExternalDisplay
        }
        let mode: DisplayMode? = if let (w, h, hz) = manual {
            display.modes.first { $0.width == w && $0.height == h && $0.hz > 0 && $0.hz <= 60 && abs($0.hz - hz) < 0.01 }
        } else { ModeSelector.automatic(display) }
        if let mode {
            let desired = DisplayRequest(displayId: display.id, modeId: mode.id, disableMirror: display.mirrored)
            if let adapter {
                var requestFailure: String?
                do {
                    if display.current != mode || display.mirrored { try adapter.request(desired) }
                } catch { requestFailure = "request failed: \(error)" }
                do {
                    let actual = try adapter.readBack(displayId: display.id)
                    guard actual.id == display.id && !actual.isBuiltin else { throw DisplayError.invalidObservation }
                    display = actual
                    if let requestFailure { degraded(requestFailure, desired) }
                    else if actual.current != mode || actual.mirrored { degraded("readback mismatch", desired) }
                    else { report = .init(status: .ok, detail: "verified isolated readback", desired: desired,
                                          verifiedAfter: start.map { $0.duration(to: clock.now) }) }
                } catch { degraded([requestFailure, "readback failed: \(error); using last observation"].compactMap { $0 }.joined(separator: "; "), desired) }
            } else { degraded("M14 unavailable; using observed mode", desired) }
        } else { degraded("no eligible requested mode", nil) }
        guard let current = display.current, current.width > 0, current.height > 0 else {
            profile = nil; degraded("external display has no readable current mode", report?.desired); throw DisplayError.invalidObservation
        }
        let pct = min(8, max(0, overscan()))
        let next = MTDisplayProfile(displayId: display.id, pixelWidth: current.width, pixelHeight: current.height,
                                    refreshHz: current.hz, scale: GeometryResolver.scale(width: current.width, height: current.height),
                                    overscanPct: pct, safeRect: GeometryResolver.safeRect(overscanPct: pct),
                                    isHDRCapable: display.hdrCapable == true, isExternal: true, frameRateSwitchable: false)
        if knownHeadless || targetID == nil { send(.attached(next)); if knownHeadless { send(.headlessExited) } }
        else if profile != next { send(.modeChanged(next)) }
        targetID = display.id; knownHeadless = false; profile = next
        return next
    }

    private func degraded(_ detail: String, _ desired: DisplayRequest?) {
        report = .init(status: .degraded, detail: detail, desired: desired, verifiedAfter: nil)
        MTLog.warn("display.recovery.degraded", ["detail": detail, "key": desired?.modeKey ?? "none"])
    }
}
