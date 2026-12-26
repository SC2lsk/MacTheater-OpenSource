// SPDX-License-Identifier: GPL-3.0-or-later
// Manual, session-scoped display trials. Playback never calls this backend.
import AppKit
import CoreGraphics
import Darwin
import IOKit.graphics
import M13Shell

enum ManualModeError: Error { case noTarget, stale, unavailable, confirmationExpired, writeFailed }
struct ManualDisplayTarget: Equatable { let id: UInt32; let uuid: String }

@MainActor protocol ManualDisplayIO: AnyObject {
    func windowTarget() -> ManualDisplayTarget?
    func modes(_ target: ManualDisplayTarget) throws -> CinemaDisplaySnapshot
    func current(_ target: ManualDisplayTarget) -> CinemaDisplayMode?
    /// CAS on display UUID, display ID and full current mode; never touches another output.
    func change(_ target: ManualDisplayTarget, from: CinemaDisplayMode, to: CinemaDisplayMode) throws
}

@MainActor final class ManualDisplayCG: ManualDisplayIO {
    weak var window: NSWindow?
    private func target(_ id: UInt32) -> ManualDisplayTarget? {
        guard id != kCGNullDirectDisplay, CGDisplayIsBuiltin(id) == 0, CGDisplayIsOnline(id) != 0,
              CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0, CGDisplayIsInMirrorSet(id) == 0,
              CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay,
              let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return .init(id:id, uuid:CFUUIDCreateString(nil,uuid) as String)
    }
    func windowTarget() -> ManualDisplayTarget? {
        guard let window, !window.isMiniaturized, window.isVisible, let screen = window.screen,
              let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        else { return nil }
        return target(id)
    }
    private func describe(_ m: CGDisplayMode) -> CinemaDisplayMode {
        .init(id:m.ioDisplayModeID, width:m.width, height:m.height, pixelWidth:m.pixelWidth, pixelHeight:m.pixelHeight,
              hz:m.refreshRate, encoding:m.pixelEncoding as String? ?? "", flags:m.ioFlags)
    }
    private func raw(_ target: ManualDisplayTarget) throws -> [Int32:CGDisplayMode] {
        guard self.target(target.id) == target else { throw ManualModeError.noTarget }
        guard let list = CGDisplayCopyAllDisplayModes(target.id, [kCGDisplayShowDuplicateLowResolutionModes:true] as CFDictionary) as? [CGDisplayMode], list.count <= 8192 else { throw ManualModeError.unavailable }
        var result = [Int32:CGDisplayMode](), collisions = Set<Int32>()
        for m in list {
            // Keep every genuine fixed, desktop-safe mode including identical dimensions/rate
            // with different IDs (e.g. HiDPI/encoding). No EDID parsing or invented rates.
            guard m.isUsableForDesktopGUI(), m.ioFlags & UInt32(kDisplayModeSafeFlag) != 0,
                  m.ioFlags & UInt32(kDisplayModeNeverShowFlag) == 0,
                  m.width > 0, m.height > 0, m.pixelWidth > 0, m.pixelHeight > 0,
                  m.refreshRate.isFinite, m.refreshRate > 0 else { continue }
            if let other = result[m.ioDisplayModeID], describe(other) != describe(m) { collisions.insert(m.ioDisplayModeID) }
            result[m.ioDisplayModeID] = m
        }
        for id in collisions { result.removeValue(forKey:id) }
        return result
    }
    func current(_ target: ManualDisplayTarget) -> CinemaDisplayMode? {
        guard self.target(target.id) == target, let m = CGDisplayCopyDisplayMode(target.id) else { return nil }
        return describe(m)
    }
    func modes(_ target: ManualDisplayTarget) throws -> CinemaDisplaySnapshot {
        guard let before = current(target) else { throw ManualModeError.noTarget }
        let rows = try raw(target).values.map(describe).sorted {
            if $0.pixelWidth != $1.pixelWidth { return $0.pixelWidth > $1.pixelWidth }
            if $0.pixelHeight != $1.pixelHeight { return $0.pixelHeight > $1.pixelHeight }
            if $0.width != $1.width { return $0.width > $1.width }
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.hz == $1.hz ? $0.id < $1.id : $0.hz > $1.hz
        }
        guard current(target) == before else { throw ManualModeError.stale }
        return .init(displayID:target.id, identity:target.uuid, current:before, modes:rows)
    }
    func change(_ target: ManualDisplayTarget, from: CinemaDisplayMode, to: CinemaDisplayMode) throws {
        let modes = try raw(target)
        guard let chosen = modes[to.id], describe(chosen) == to, current(target) == from else { throw ManualModeError.stale }
        guard to != from else { return }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { throw ManualModeError.writeFailed }
        guard current(target) == from, CGConfigureDisplayWithDisplayMode(cfg,target.id,chosen,nil) == .success else {
            CGCancelDisplayConfiguration(cfg); throw ManualModeError.writeFailed
        }
        // WindowServer drops this process's configuration on termination; no permanent/session mode writes.
        guard CGCompleteDisplayConfiguration(cfg,.forAppOnly) == .success, current(target) == to else { throw ManualModeError.writeFailed }
    }
}

@MainActor final class CinemaManualDisplay {
    private struct Lease {
        let target:ManualDisplayTarget, original:CinemaDisplayMode
        var kept:CinemaDisplayMode, owned:CinemaDisplayMode
    }
    private struct Trial { let token:UUID; let deadline:ContinuousClock.Instant }
    private let io:any ManualDisplayIO
    private let timeout:Duration
    private let now:() -> ContinuousClock.Instant
    private var lease:Lease?, trial:Trial?, watcher:Task<Void,Never>?, closed=false
    init(io:any ManualDisplayIO, timeout:Duration = .seconds(15), now:@escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.io=io; self.timeout=timeout; self.now=now
    }
    var backend: CinemaDisplayBackend {
        .init(read:{ try self.read() }, preview:{ try self.preview($0,$1) }, finish:{ try self.finish($0,$1) })
    }
    private func discard() { lease=nil; trial=nil; watcher?.cancel(); watcher=nil }
    private func monitor() {
        guard watcher == nil, lease != nil else { return }; watcher=Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                self?.reconcile()
            }
        }
    }
    // No fallback to main/first display. On helper errors restore ONLY an unchanged mode we actually own.
    // If the same sink disappeared or an independent mode change won, do not overwrite it.
    private func restore(full:Bool) throws {
        guard var l=lease else { return }
        guard io.current(l.target) == l.owned else { discard(); return }
        let back=full ? l.original : l.kept
        if back != l.owned { try io.change(l.target,from:l.owned,to:back) }
        l.owned=back; trial=nil
        if full || back == l.original { discard() } else { lease=l }
    }
    func reconcile() {
        guard let l=lease else { return }
        if closed || io.windowTarget() != l.target { try? restore(full:true); return }
        if io.current(l.target) != l.owned { discard(); return }
        if let trial, now() >= trial.deadline { try? restore(full:false) }
    }
    func close() { closed=true; try? restore(full:true); watcher?.cancel(); watcher=nil }
    func read() throws -> CinemaDisplaySnapshot {
        reconcile()
        guard !closed, let target=io.windowTarget() else { throw ManualModeError.noTarget }
        return try io.modes(target)
    }
    func preview(_ snapshot:CinemaDisplaySnapshot,_ id:Int32) throws -> CinemaDisplayTrial {
        let fresh=try read()
        guard trial==nil, fresh.displayID==snapshot.displayID, fresh.identity==snapshot.identity, fresh.current==snapshot.current,
              fresh.modes.contains(fresh.current), let selected=fresh.modes.first(where:{$0.id==id}),
              snapshot.modes.contains(selected), selected != fresh.current else { throw ManualModeError.stale }
        let target=ManualDisplayTarget(id:fresh.displayID,uuid:fresh.identity)
        guard io.windowTarget()==target, lease.map({ $0.target==target && $0.owned==fresh.current }) ?? true else { throw ManualModeError.stale }
        let oldLease=lease
        var staged=oldLease ?? .init(target:target,original:fresh.current,kept:fresh.current,owned:fresh.current)
        staged.owned=selected;lease=staged
        let ticket=Trial(token:UUID(), deadline:now().advanced(by:timeout));trial=ticket;monitor()
        do {
            try io.change(target,from:fresh.current,to:selected)
            let after=try io.modes(target)
            guard after.current==selected, io.windowTarget()==target else { throw ManualModeError.stale }
            return .init(token:ticket.token,snapshot:after,deadline:ticket.deadline)
        } catch {
            if io.current(target)==fresh.current { lease=oldLease;trial=nil;if lease==nil {discard()} }
            else { try? restore(full:io.windowTarget() != target) }
            throw error
        }
    }
    func finish(_ ticket:CinemaDisplayTrial,_ keep:Bool) throws -> CinemaDisplaySnapshot {
        reconcile()
        guard !closed, let pending=trial, pending.token==ticket.token, now()<pending.deadline, var l=lease,
              io.windowTarget()==l.target, io.current(l.target)==l.owned else { throw ManualModeError.confirmationExpired }
        if keep { l.kept=l.owned; lease=l; trial=nil; if l.kept==l.original {discard()} }
        else { try restore(full:false) }
        return try read()
    }
}
