// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import Foundation

@MainActor public final class T19ExitFlow: ObservableObject {
    enum Page { case hidden, loading, choices, keep, stage, working, failure, blocked, uninstall, instructions }
    @Published private(set) var page: Page = .hidden
    @Published private(set) var plan: T19Plan?
    @Published private(set) var selection = 0
    @Published private(set) var seconds = 10
    @Published private(set) var detail = false
    @Published private(set) var note = ""
    @Published private(set) var failedKeys: [String] = []
    @Published private(set) var held = false
    public var isPresented: Bool { page != .hidden }
    var options: [String] { switch page {
    case .choices: ["还原并退出", "保持设置退出", "还原到阶段入口", detail ? "收起差异" : "展开差异"]
    case .keep: ["按住确认 2 秒", "返回"]
    case .stage: ["确认还原到阶段入口并退出", "返回"]
    case .failure: ["重试还原", "导出报告", "仍要退出"]
    case .blocked, .instructions: ["返回"]
    case .uninstall: ["取消", "查看卸载指引"]
    default: [] } }
    var writable: Bool { plan.map(ports.canRestore) == true }
    public private(set) var ports: T19ExitPorts
    /// Hot-swap only outside a session; never change the backend between apply and read-back.
    @discardableResult public func install(ports: T19ExitPorts) -> Bool {
        guard !stopped, !isPresented else { return false }; cancelHolds(); self.ports = ports; return true
    }
    private let onExit: @MainActor () -> Void
    private var stopped = false
    private var work: Task<Void,Never>?
    /// A wake prompt can displace a read-only preview, never an authorized in-flight transaction.
    func dismissPreviewForWake() {
        guard !stopped, page != .working else { return }
        work?.cancel(); work = nil; go(.hidden); plan = nil
    }
    public func shutdown() {
        stopped = true; work?.cancel(); work = nil; go(.hidden); plan = nil
    }
    private var menuBegan: ContinuousClock.Instant?, confirmBegan: ContinuousClock.Instant?
    private var ticket = UUID(), menuDown = false, aDown = false
    private var menuTask: Task<Void,Never>?, holdTask: Task<Void,Never>?, timer: Task<Void,Never>?
    private(set) var event: T19Event?
    public init(ports: T19ExitPorts = .unavailable, onExit: @escaping @MainActor () -> Void = {}) { self.ports = ports; self.onExit = onExit }
    deinit { work?.cancel(); menuTask?.cancel(); holdTask?.cancel(); timer?.cancel() }
    private func go(_ next: Page) {
        ticket = UUID(); timer?.cancel(); cancelHolds(); page = next; selection = 0; note = ""
    }
    public func cancelHolds() {
        menuTask?.cancel(); holdTask?.cancel(); menuDown = false; aDown = false; held = false; menuBegan = nil; confirmBegan = nil
    }
    public func menu(pressed: Bool) {
        if !pressed {
            let qualified = menuDown && menuBegan.map { $0.duration(to:.now) >= .seconds(3) } == true
            menuDown = false; menuBegan = nil; menuTask?.cancel(); if qualified { open() }; return
        }
        guard !stopped, !isPresented, !menuDown else { return }; menuDown = true
        let begin = ContinuousClock.now; menuBegan = begin; let deadline = begin + .seconds(3)
        menuTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline, tolerance: .zero) } catch { return }
            guard let self, menuDown, !isPresented else { return }; open()
        }
    }
    /// Single-shot confirm presses are navigation only. Keep-settings authorization never flows through activate().
    public func confirm(pressed: Bool) {
        if !pressed {
            guard aDown else { return }; aDown = false; held = false; holdTask?.cancel()
            if page == .keep && selection == 0 {
                if confirmBegan.map({ $0.duration(to:.now) >= .seconds(2) }) == true { explicitExit(.keep) }
            } else { activate() }; confirmBegan = nil; return
        }
        guard isPresented, !aDown else { return }; aDown = true
        if page == .choices { countdown() }
        guard page == .keep, selection == 0 else { return }; held = true
        let begin = ContinuousClock.now; confirmBegan = begin; let deadline = begin + .seconds(2)
        holdTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline, tolerance: .zero) } catch { return }
            guard let self, aDown, page == .keep, selection == 0 else { return }; explicitExit(.keep)
        }
    }
    public func open() { guard !stopped, !isPresented else { return }; failedKeys = []; detail = false; event = nil; prepare(.session) }
    public func openUninstall() { guard !stopped, !isPresented else { return }; go(.uninstall) }
    private func prepare(_ target: T19Target) {
        go(.loading); plan = nil; let id = ticket
        work = Task { [weak self] in
            guard let self, !stopped, !Task.isCancelled else { return }
            do {
                guard try await ports.pauseIfNeeded(), ticket == id else { throw T19PortsUnavailable() }
                let p = try await ports.prepare(target); guard ticket == id else { return }
                guard p.target == target, !p.sessionID.isEmpty, !p.snapshotID.isEmpty,
                      !p.keys.isEmpty, !p.keys.contains(where: { $0.name.isEmpty }), Set(p.keys.map(\.name)).count == p.keys.count else { throw T19PortsUnavailable() }
                plan = p; go(target == .session ? .choices : .stage); countdown()
            } catch { if ticket == id { go(.blocked); note = "未确认播放已暂停，或无法取得完整授权快照。没有执行还原或退出。" } }
        }
    }
    private func countdown() {
        timer?.cancel(); guard page == .choices, writable else { return }; seconds = 10
        let id = ticket, deadline = ContinuousClock.now + .seconds(10)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                let remaining = ContinuousClock.now.duration(to: deadline).components
                let n = max(0, Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
                guard self?.ticket == id else { return }; self?.seconds = n
                if n == 0 { self?.restore(); return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }
    public func move(_ delta: Int) {
        guard !options.isEmpty, delta != 0 else { return }; cancelHolds(); selection = max(0,min(options.count-1,selection+delta.signum())); countdown()
    }
    func choose(_ index: Int) { guard options.indices.contains(index) else { return }; selection = index; activate() }
    public func activate() {
        switch (page, selection) {
        case (.choices,0), (.stage,0), (.failure,0): restore()
        case (.choices,1): go(.keep)
        case (.choices,2): prepare(.stage)
        case (.choices,3): detail.toggle(); countdown()
        case (.keep,0): note = "请持续按住确认键两秒；点按不会退出。"
        case (.keep,1), (.stage,1), (.blocked,_), (.instructions,_), (.uninstall,0): back()
        case (.failure,1): export()
        case (.failure,2): explicitExit(.despiteFailure)
        case (.uninstall,1): go(.instructions)
        default: break
        }
    }
    public func back() {
        switch page {
        case .working: break // A commit may be in flight: never silently discard its read-back.
        case .keep: go(.choices); countdown()
        case .stage: prepare(.session)
        default: go(.hidden); plan = nil
        }
    }
    private func finish() { go(.hidden); plan = nil; onExit() }
    private func restore() {
        guard let p = plan, [.choices,.stage,.failure].contains(page) else { return }
        guard ports.canRestore(p) else { note = "当前仅能预览，未授权还原。没有退出。"; return }
        go(.working); let id = ticket, start = ContinuousClock.now
        work = Task { [weak self] in
            guard let self, !stopped, !Task.isCancelled else { return }; var applied = true, verified = false
            do { try await ports.apply(p) } catch { applied = false }
            guard !stopped, ticket == id else { return }
            var residual = p.keys.map(\.name)
            do {
                let r = try await ports.readBack(p)
                if r.sessionID == p.sessionID, r.snapshotID == p.snapshotID {
                    let expected = Set(p.keys.map(\.name))
                    residual = (p.keys.filter { r.values[$0.name] != $0.expected }.map(\.name) + r.values.keys.filter { !expected.contains($0) }).sorted(); verified = true
                }
            } catch { /* Cannot verify: every key remains unconfirmed. */ }
            guard !stopped, ticket == id else { return }
            let ok = verified && applied && residual.isEmpty
            let d = start.duration(to: .now).components, unresolved = Set(residual)
            let e = T19Event(sessionID:p.sessionID,snapshotID:p.snapshotID,result:ok ? "verified" : (!verified ? "readback-unverified" : (applied ? "residual" : "apply-failed")),restoredCount:verified ? p.keys.filter { $0.current != $0.expected && !unresolved.contains($0.name) }.count : 0,failedKeys:residual,elapsedMs:Int(d.seconds)*1000 + Int(d.attoseconds/1_000_000_000_000_000))
            event = e; failedKeys = residual; ports.record(e)
            if ok { finish() } else { go(.failure); note = "还原或独立回读未通过；没有退出。" }
        }
    }
    private func explicitExit(_ reason: T19ExitReason) {
        guard let p = plan else { return }; let old = page; go(.working)
        work = Task { [weak self] in
            guard let self, !stopped, !Task.isCancelled else { return }; do {
                try await ports.authorizeExit(p,reason)
                guard !stopped else { return }; ports.record(T19Event(sessionID:p.sessionID,snapshotID:p.snapshotID,result:reason == .keep ? "kept" : "exit-with-failure",restoredCount:0,failedKeys:reason == .keep ? [] : failedKeys,elapsedMs:0)); finish()
            } catch { guard !stopped else { return }; go(old); note = "未获退出授权；没有退出。" }
        }
    }
    private func export() {
        guard let e = event else { return }; go(.working)
        work = Task { [weak self] in guard let self, !stopped, !Task.isCancelled else { return }; do { try await ports.export(e); guard !stopped else { return }; go(.failure); note = "报告已导出。" } catch { guard !stopped else { return }; go(.failure); note = "报告未导出。" } }
    }
}
