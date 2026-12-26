// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import ContractKit
import Foundation

@MainActor public final class T18AlertCenter: ObservableObject {
    public struct Record: Identifiable { public let id = UUID(); public let alert: MTAlert; public let decision: String }
    @Published public private(set) var history: [Record] = []
    @Published private(set) var inline = false
    private var interruptions: [TimeInterval] = []
    public func isMuted(_ a: MTAlert) -> Bool { muted.contains(key(a)) }
    public func setMuted(_ value: Bool, for a: MTAlert) {
        let k = key(a); if value { muted.insert(k); queue.removeAll { key($0) == k }; if current.map(key) == k { dismiss() } } else { muted.remove(k) }; objectWillChange.send()
    }
    public func retract(dedupeKey k: String) {
        let removed = queue.filter { key($0) == k }; queue.removeAll { key($0) == k }
        for event in removed { audit(event,"误报已撤回") }
        if let a = current, key(a) == k { audit(a,"误报已撤回"); dismiss() }
        seen[k] = now()
    }
    private func audit(_ a: MTAlert, _ outcome: String) {
        history.append(Record(alert:a,decision:outcome)); if history.count > 100 { history.removeFirst() }
    }
    @Published private(set) var current: MTAlert?
    @Published private(set) var focus = 0
    public var onAction: ((MTAlertAction) -> Void)?
    private var playing = false, muted = Set<String>(), seen: [String: TimeInterval] = [:], queue: [MTAlert] = []
    private var expiry: Task<Void, Never>?, generation = UUID()
    private let now: () -> TimeInterval, sleep: (Duration) async throws -> Void
    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) { self.now = now; self.sleep = sleep }
    var pendingCount: Int { queue.count }
    private func key(_ a: MTAlert) -> String { a.dedupeKey.isEmpty ? a.code : a.dedupeKey }
    func present(_ a: MTAlert) {
        let time = now(), k = key(a); seen = seen.filter { time - $0.value < 1800 }
        let expected = ["page.loaded","media.paused","navigation.cancelled","recovery.succeeded","nas.connected","module.disabled","permission.unrequested","power.saved","module.installed","module.enabled","module.uninstalled","popup.blocked","profile.applied","cache.cleared"]
        guard a.surface != .silent, a.severity != .info, !expected.contains(a.code), !muted.contains(k), seen[k] == nil, !queue.contains(where: { key($0) == k }) else { audit(a,"静默"); return }
        if current == nil { show(a); return }
        queue.append(a)
        if queue.count > 3 {
            func rank(_ x: MTAlert) -> Int { switch x.severity { case .critical: 2; case .warn: 1; case .info: 0 } }
            let minRank = queue.map(rank).min()!
            if let lastLow = queue.lastIndex(where: { rank($0) == minRank }) { queue.remove(at: lastLow) }
        }
    }
    func playbackChanged(_ value: Bool) {
        playing = value
        if value, var a = current, a.surface == .overlay { a.surface = .toast; current = a; focus = 0; arm(4) }
    }
    private func show(_ a: MTAlert) {
        var a = a; let time = now(); interruptions.removeAll { time - $0 >= 3600 }
        inline = !playing && a.severity == .warn
        if playing || inline || interruptions.count >= 2 { a.surface = .toast }
        if a.surface == .overlay { interruptions.append(time) }
        audit(a, inline ? "内联" : (a.surface == .overlay ? "需决策" : "轻提示"))
        current = a; focus = 0; seen[key(a)] = time; arm(a.surface == .overlay ? 15 : 4)
    }
    private func arm(_ seconds: Int) {
        expiry?.cancel(); let id = UUID(); generation = id
        let sleep = self.sleep
        expiry = Task { [weak self] in
            do { try await sleep(.seconds(seconds)) } catch { return }
            guard !Task.isCancelled, let self, generation == id else { return }; dismiss()
        }
    }
    func dismiss(mute: Bool = false) {
        if mute, let a = current { let k = key(a); muted.insert(k); queue.removeAll(where: { key($0) == k }) }
        expiry?.cancel(); expiry = nil; generation = UUID(); current = nil; focus = 0
        if !queue.isEmpty { show(queue.removeFirst()) }
    }
    var commandCount: Int { onAction == nil ? 0 : current?.actions.count ?? 0 }
    func activate(_ index: Int) {
        guard let a = current, a.surface == .overlay else { return }
        if index == 0 { dismiss() } else if index == 1 { dismiss(mute: true) }
        else if onAction != nil, a.actions.indices.contains(index-2) { let action = a.actions[index-2]; dismiss(); onAction?(action) }
    }
    func handle(_ input: MTInputEvent) -> Bool {
        guard current?.surface == .overlay else { return false }
        switch input {
        case .move(.left), .key(.left), .move(.up), .key(.up): focus = max(0,focus-1); arm(15)
        case .move(.right), .key(.right), .move(.down), .key(.down): focus = min(1+commandCount,focus+1); arm(15)
        case .confirm, .key(.enter): activate(focus)
        case .back, .key(.escape), .key(.backspace): dismiss()
        default: break
        }; return true
    }
    deinit { expiry?.cancel() }
}
