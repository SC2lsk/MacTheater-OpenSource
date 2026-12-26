// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 文件: MpvSession.swift · 责任: 仅供 PlayerService 使用的 C 句柄生命周期
#if canImport(CMpv)
import CMpv
import ContractKit
import CoreKit
import Dispatch
import Foundation

// Borrowed address for the render API only; lifetime is owned by MpvSession.
struct MpvRenderHandle: Sendable, Equatable {
    let address: UInt
    let lifetime: UUID
    var pointer: OpaquePointer { OpaquePointer(bitPattern: address)! }
}

// Client commands, event consumption and explicit close run in PlayerService.
final class MpvSession {
    let handle: OpaquePointer
    private let lifetime = UUID()
    var renderHandle: MpvRenderHandle { .init(address: UInt(bitPattern: handle), lifetime: lifetime) }
    private let wakeup: DispatchSourceUserDataOr
    private let retainedRelay: Unmanaged<WakeupRelay>
    private let surface: CinemaVideoSurface?
    var sourceFile: ReadOnlyMediaFile?
    var pendingBind: Task<Void, Error>?
    private var closed = false
    // Per-handle only; never inherited by the next movie or written to settings.
    var motionRestoreHW: String?
    var motionGraph: String?
    func number(_ name: String) -> Double? {
        var value = 0.0
        guard mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0, value.isFinite else { return nil }
        return value
    }
    func compatibleClock() -> Bool { number("speed").map { abs($0 - 1) < 0.000001 } == true }

    /// Hints to the VO of this one mpv handle. The generic VO uses display-fps-override
    /// before calculating its vsync interval, including vo=libmpv (mpv video/out/vo.c).
    /// Never write speed: the bounded correction belongs solely to mpv's display sync.
    func configureFixedPacing(hz: Double?, sourceFPS: Double?) -> Bool {
        let targetHz = CinemaRefreshPolicy.fixedHz(hz) ?? 0
        let sync = targetHz > 0 ? "display-resample" : "audio"
        let correction = CinemaRefreshPolicy.videoLimitPercent(hz: hz, sourceFPS: sourceFPS)
        func numeric(_ key: String, _ target: Double) -> Bool {
            if let current = number(key), abs(current - target) < 0.000001 { return true }
            var v = target
            return mpv_set_property(handle, key, MPV_FORMAT_DOUBLE, &v) >= 0
        }
        if numeric("display-fps-override", targetHz), numeric("video-sync-max-video-change", correction),
           string("video-sync") == sync || set("video-sync", sync) { return true }
        _ = set("video-sync", "audio"); _ = numeric("display-fps-override", 0)
        return false
    }

    init(windowID: Int64?, headless: Bool, surface: CinemaVideoSurface?, wake: @escaping @Sendable () -> Void) throws {
        guard let handle = mpv_create() else { throw Self.initializationError() }
        do {
            var settings: [(String, String)] = [
                ("config", "no"), ("idle", "yes"), ("access-references", "no"),
                ("resume-playback", "no"), ("save-position-on-quit", "no"),
                ("load-scripts", "no"), ("audio-spdif", ""),
                ("vo", surface != nil ? "libmpv" : (headless ? "null" : "gpu-next")),
                ("hwdec", headless ? "no" : (surface == nil ? "videotoolbox" : "auto")), ("tone-mapping", "bt.2390"),
                ("sub-ass-override", "scale"), ("sub-auto", "exact")
            ]
            if surface != nil {
                settings += [("keepaspect", "yes"), ("video-unscaled", "no"), ("panscan", "0"),
                             ("hwdec-software-fallback", "yes"), ("audio-pitch-correction", "yes"),
                             ("video-sync", "audio"), ("video-sync-max-factor", "2"),
                             ("video-sync-max-video-change", "0"), ("video-sync-max-audio-change", "0.125")]
            } else if let windowID { settings.append(("wid", String(windowID))) }
            if headless { settings.append(("ao", "null")) }
            for (key, value) in settings {
                let result = mpv_set_option_string(handle, key, value)
                guard result >= 0 else { throw Self.initializationError("\(key): \(result)") }
            }
            let result = mpv_initialize(handle)
            guard result >= 0 else { throw Self.initializationError("libmpv \(result)") }
            // Property notifications may coalesce to unavailable if EOF beats the client queue.
            // This documented mpv barrier allows one duration read before playback can finish.
            let hook = mpv_hook_add(handle, 8, "on_loaded", 0)
            guard hook >= 0 else { throw Self.initializationError("on_loaded: \(hook)") }
            for (id, property) in ["time-pos", "duration", "demuxer-cache-duration"].enumerated() {
                _ = mpv_observe_property(handle, UInt64(id + 2), property, MPV_FORMAT_DOUBLE)
            }
            _ = mpv_observe_property(handle, 5, "pause", MPV_FORMAT_FLAG)
            _ = mpv_observe_property(handle, 6, "paused-for-cache", MPV_FORMAT_FLAG)
            if surface != nil { _ = mpv_observe_property(handle, 7, "hwdec-current", MPV_FORMAT_STRING) }
            // Diagnostic opt-in: MT_MPV_LOG=all=v,vo=v,display-sync=v feeds libmpv's own
            // pacing/drop decisions to the process stderr for the running session.
            if let level = ProcessInfo.processInfo.environment["MT_MPV_LOG"], !level.isEmpty {
                _ = mpv_set_property_string(handle, "msg-level", level)
            }
        } catch {
            mpv_terminate_destroy(handle)
            throw error
        }
        self.handle = handle
        self.surface = surface
        let source = DispatchSource.makeUserDataOrSource()
        wakeup = source
        source.setEventHandler(handler: wake)
        source.resume()
        retainedRelay = Unmanaged.passRetained(WakeupRelay(source))
        mpv_set_wakeup_callback(handle, { opaque in
            guard let opaque else { return }
            // libmpv 持锁调用：只发唤醒信号，不阻塞，不从回调调用 libmpv。
            Unmanaged<WakeupRelay>.fromOpaque(opaque).takeUnretainedValue().source.or(data: 1)
        }, retainedRelay.toOpaque())
    }

    @discardableResult func set(_ property: String, _ value: String) -> Bool {
        mpv_set_property_string(handle, property, value) >= 0
    }

    @discardableResult func command(_ args: [String], replyID: UInt64 = 0) -> Bool {
        let strings = args.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        guard !strings.contains(where: { $0 == nil }) else { return false }
        var vector = strings.map { $0.map { UnsafePointer<CChar>($0) } }
        vector.append(nil)
        return mpv_command_async(handle, replyID, &vector) >= 0
    }

    /// Read the native decoder inventory in one client call. Human-readable output is not an API.
    func decoderDrivers(for codec: String) -> [String] {
        var node = mpv_node()
        guard mpv_get_property(handle, "decoder-list", MPV_FORMAT_NODE, &node) >= 0 else { return [] }
        defer { mpv_free_node_contents(&node) }
        guard node.format == MPV_FORMAT_NODE_ARRAY, let list = node.u.list?.pointee,
              (0...4096).contains(list.num), let rows = list.values else { return [] }
        var result: [String] = []
        for i in 0..<Int(list.num) {
            guard rows[i].format == MPV_FORMAT_NODE_MAP, let map = rows[i].u.list?.pointee,
                  (0...32).contains(map.num), let keys = map.keys, let values = map.values else { continue }
            var name: String?, driver: String?
            for k in 0..<Int(map.num) {
                guard let key = keys[k], values[k].format == MPV_FORMAT_STRING, let text = values[k].u.string else { continue }
                switch String(cString:key) {
                case "codec": name = String(validatingCString:text)
                case "driver": driver = String(validatingCString:text)
                default: break
                }
            }
            if name == codec, let driver, !driver.isEmpty, !result.contains(driver) { result.append(driver) }
        }
        return result
    }

    func milliseconds(_ property: String) -> Int64? {
        var seconds = 0.0
        guard mpv_get_property(handle, property, MPV_FORMAT_DOUBLE, &seconds) >= 0 else { return nil }
        return Self.toMilliseconds(seconds)
    }

    func string(_ property: String) -> String? {
        guard let value = mpv_get_property_string(handle, property) else { return nil }
        defer { mpv_free(value) }
        return String(validatingCString: value)
    }

    static func toMilliseconds(_ seconds: Double) -> Int64? {
        let ms = (seconds * 1000).rounded()
        guard ms.isFinite, ms >= 0, ms < Double(Int64.max) else { return nil }
        return Int64(ms)
    }

    private static func initializationError(_ detail: String? = nil) -> MTError {
        MTError(code: .dependencyUnavailable, message: Strings.engineUnavailable, detail: detail)
    }

    // Transfer exclusive destruction ownership. For a cinema session, wait for GL unbind first.
    func beginClose() -> Task<Void, Never>? {
        guard !closed else { return nil }
        closed = true
        return Self.dispose(renderHandle, surface: surface, pendingBind: pendingBind, sourceFile: sourceFile, wakeup: wakeup, relay: retainedRelay)
    }

    private static func destroy(_ handle: MpvRenderHandle, wakeup: DispatchSourceUserDataOr,
                                relay: Unmanaged<WakeupRelay>) {
        mpv_set_wakeup_callback(handle.pointer, nil, nil)
        wakeup.cancel()
        mpv_terminate_destroy(handle.pointer)
        relay.release()
    }

    private static func dispose(_ identifier: MpvRenderHandle, surface: CinemaVideoSurface?,
                                pendingBind: Task<Void, Error>?, sourceFile: ReadOnlyMediaFile?, wakeup: DispatchSourceUserDataOr,
                                relay: Unmanaged<WakeupRelay>) -> Task<Void, Never>? {
        guard let surface else {
            withExtendedLifetime(sourceFile) { destroy(identifier, wakeup: wakeup, relay: relay) }
            return nil
        }
        let relayAddress = UInt(bitPattern: relay.toOpaque())
        pendingBind?.cancel()
        return Task.detached {
            // If bind had already entered MainActor, keep the handle alive until it returns.
            if let pendingBind { _ = await pendingBind.result }
            await surface.unbind(identifier)
            let relay = Unmanaged<WakeupRelay>.fromOpaque(UnsafeRawPointer(bitPattern: relayAddress)!)
            withExtendedLifetime(sourceFile) { Self.destroy(identifier, wakeup: wakeup, relay: relay) }
        }
    }

    deinit {
        // Last-resort safety if the host drops the player without awaiting detach.
        if !closed {
            _ = Self.dispose(renderHandle, surface: surface, pendingBind: pendingBind, sourceFile: sourceFile, wakeup: wakeup, relay: retainedRelay)
        }
    }
}

private final class WakeupRelay {
    let source: DispatchSourceUserDataOr
    init(_ source: DispatchSourceUserDataOr) { self.source = source }
}
#endif
