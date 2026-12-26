// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import IOKit
import M01Power
import M14Ops
import SwiftUI

private struct PowerRow: Identifiable {
    let key: String, title: String, scope: String
    let actual: M01StateValue?, grant: M01ScopedReading?
    var id: String { key + scope }
    func describe(_ v: M01StateValue?) -> String {
        switch v { case .bool(let b): b ? "开启" : "关闭"; case .int(let n): "\(n) 分钟"; default: "未知" }
    }
}

/// Journal is opened only for an explicit confirmed transition. No user agent executes pmset writes.
/// 1.5.0.18：开发快照在 M01 验签失败时只读执行 `pmset -g` 展示当前值（不写任何系统设置）。
private enum PowerJournalBridge {
    enum Failure: String, LocalizedError {
        case baseline = "本机 S0 未通过指纹、内容或授权摘要校验。"
        case conflict = "实际值或授权已变化；请重新读取。"
        case busy = "存在未结案写入。请先人工核对 journal；不会自动重放。"
        case readback = "未能独立回读确认。请检查实际状态，不要重复提交。"
        var errorDescription: String? { rawValue }
    }
    static func validate(_ readings: [M01ScopedReading], paths: MTStatePaths) throws -> String {
        guard !readings.isEmpty, FileManager.default.fileExists(atPath: paths.baselineFile.path) else { throw Failure.baseline }
        let service = try MTStateService(paths: paths); defer { service.close() }
        _ = try service.verifyBaseline()
        let hash = SHA256.hash(data: try Data(contentsOf: paths.baselineFile)).map { String(format: "%02x", $0) }.joined()
        guard readings.allSatisfy({ $0.baselineSHA256 == hash }) else { throw Failure.baseline }; return hash
    }
    static func submit(_ row: M01ScopedReading, restore: Bool) async throws {
        let client = M01XPCClient(), paths = MTStatePaths()
        let live = try await client.approvedReadings()
        let digest = try validate(live, paths: paths)
        guard let fresh = live.first(where: { $0.baselineSHA256 == row.baselineSHA256 && $0.grant == row.grant && $0.actual == row.actual }), let before = row.actual, let spec = MTStateRegistry.key(for: row.grant.key),
              before == (restore ? row.grant.target : row.grant.original) else { throw Failure.conflict }
        let target = restore ? row.grant.original : row.grant.target
        func record(_ v: M01StateValue) throws -> MTStateRecord {
            let value = try JSONDecoder().decode(MTStateValue.self, from: JSONEncoder().encode(v))
            return .init(type: spec.type, value: value, stateClass: spec.class, source: "m01.reviewed")
        }
        let journal = try MTStateJournal(paths: paths); defer { journal.close() }
        let lock = try journal.acquireExecutionLock(); defer { withExtendedLifetime(lock) {} }
        guard try journal.pending().isEmpty else { throw Failure.busy }
        let plan = try MTStatePlannedChange(key: spec.name, action: .set, before: record(before), after: record(target), stateClass: spec.class, requiresRoot: true, bestEffort: false, scope: row.grant.scope.rawValue, reason: "explicit-power-approval")
        let id = try journal.begin(plan)
        do {
            let reply = try await client.applyReviewed(.init(journalID: id, nonce: fresh.nonce, baselineSHA256: digest, grant: row.grant, from: before, to: target))
            guard reply.count == 1, reply[0].key == spec.name, reply[0].scope == row.grant.scope,
                  try await client.approvedReadings().contains(where: { $0.grant == row.grant && $0.actual == target && $0.baselineSHA256 == digest }) else { throw Failure.readback }
        } catch {
            try journal.finish(id, state: .failed, error: "写入或回读未确认；禁止自动重放。")
            throw error
        }
        try journal.finish(id, state: .done, error: nil)
    }
}

@MainActor private final class PowerPanelModel: ObservableObject {
    @Published var rows: [PowerRow] = []
    @Published var access = "正在检查签名与授权…"
    @Published var message = ""
    @Published var telemetry = "正在读取…"
    @Published var busy = false
    @Published var selection: (M01ScopedReading, Bool)?
    @Published var confirm = false
    private static let keys = [("power.disablesleep", "禁止系统睡眠"), ("power.sleep", "系统睡眠计时"), ("power.displaysleep", "显示器睡眠计时"), ("power.lidwake", "开盖唤醒")]
    func apply(_ choice: (M01ScopedReading, Bool)) async {
        guard !busy else { return }; busy = true
        do { try await PowerJournalBridge.submit(choice.0, restore: choice.1); message = "写入已回读确认，已记录 journal。" }
        catch { message = "应用失败或结果未知：\(error.localizedDescription)" }
        busy = false; selection = nil; await refresh()
    }
    func refresh() async {
        guard !busy else { return }; busy = true; defer { busy = false }
        let ac = HomeDisplayLease.systemOnAC().map { $0 ? "交流供电" : "电池供电" } ?? "未知"
        let lid = ClamshellMonitor.system.lidClosed().map { $0 ? "合盖" : "开盖" } ?? "未知"
        telemetry = "供电：\(ac)　盖状态：\(lid)　热压力：\(PowerSample.systemThermalPressure ?? "未知")"
        let client = M01XPCClient(); var values: [String: M01StateValue] = [:]; var grants: [M01ScopedReading] = []
        var readOnlyFallback = false
        do {
            values = try await client.readState(Self.keys.map(\.0))
            let readings = try await client.approvedReadings()
            _ = try await Task.detached { try PowerJournalBridge.validate(readings, paths: MTStatePaths()) }.value
            grants = readings; access = "已验证双方签名、本机 S0 和逐项写授权。"
        } catch M01XPCError.untrustedLocalSignature {
            access = DevelopmentChannel.enabled
                ? "开发版只读：M01 电源守护要求 Developer ID 签名与硬化运行时，开发包（ad-hoc）无法通过验签；只能读取当前值，不能应用或恢复。"
                : "开发期只读：当前应用不具备受信任的 Developer ID 签名，不能应用或恢复。"
            readOnlyFallback = DevelopmentChannel.enabled
        }
        catch {
            access = "只读：签名 daemon、S0 或逐项授权未通过（\(error.localizedDescription)）。"
            readOnlyFallback = DevelopmentChannel.enabled
        }
        // 1.5.0.18：开发快照在 M01 写路径不可用时仍能读到真实当前值；只读回读，不绕过签名/授权。
        if readOnlyFallback { values = await Self.readOnlyStates() }
        if values["power.disablesleep"] == nil { values["power.disablesleep"] = Self.sleepDisabled() }
        let names = Dictionary(uniqueKeysWithValues: Self.keys)
        rows = grants.map { PowerRow(key: $0.grant.key, title: names[$0.grant.key] ?? $0.grant.key, scope: $0.grant.scope.rawValue, actual: $0.actual, grant: $0) }
        rows += Self.keys.filter { key, _ in !grants.contains { $0.grant.key == key } }.map { PowerRow(key: $0.0, title: $0.1, scope: "当前", actual: values[$0.0], grant: nil) }
    }
    /// 1.5.0.18：M01 daemon 验签失败时的开发只读回退。只跑 `pmset -g` 读取，不写系统设置。
    private static func readOnlyStates() async -> [String: M01StateValue] {
        guard DevelopmentChannel.enabled else { return [:] }
        let settings = await Task.detached(priority: .utility) { (try? PMSetController().active()) ?? [:] }.value
        let readings = PowerReadOnlyReadings(settings: settings)
        var values: [String: M01StateValue] = [:]
        if let v = readings.sleepDisabled { values["power.disablesleep"] = .bool(v) }
        if let v = readings.sleepMinutes { values["power.sleep"] = .int(Int64(v)) }
        if let v = readings.displaySleepMinutes { values["power.displaysleep"] = .int(Int64(v)) }
        if let v = readings.lidWake { values["power.lidwake"] = .bool(v) }
        return values
    }
    private static func sleepDisabled() -> M01StateValue? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }; defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(), CFGetTypeID(raw) == CFBooleanGetTypeID(), let flag = raw as? Bool else { return nil }
        return .bool(flag)
    }
}

@MainActor struct PowerManagementView: View {
    @StateObject private var model = PowerPanelModel()
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 14) {
            Text("电源与待机").font(.title2.bold())
            Text(model.telemetry).foregroundStyle(.secondary)
            Text(model.access).accessibilityLabel("写入权限：\(model.access)")
            Text("家电态可延后睡眠、增加耗电；普通模式仅恢复各作用域已批准的原值。不会修改 FileVault、自动登录或账户。")
            ForEach(model.rows) { row in
                GroupBox { VStack(alignment: .leading, spacing: 6) {
                    Text("\(row.title) · \(row.scope)").bold()
                    Text("实际值：\(row.describe(row.actual))")
                    if let r = row.grant {
                        Text("家电态目标：\(row.describe(r.grant.target))　普通模式：\(row.describe(r.grant.original))")
                        Text(r.actual == nil ? "状态：未知" : r.actual == r.grant.target ? "状态：家电态已生效" : r.actual == r.grant.original ? "状态：普通模式已生效" : "状态：原值冲突 · 禁止写入")
                        HStack { Button("应用家电态") { model.selection = (r, false); model.confirm = true }.disabled(r.actual != r.grant.original)
                            Button("恢复普通模式") { model.selection = (r, true); model.confirm = true }.disabled(r.actual != r.grant.target) }
                    } else { Text("期望值：未授权　状态：\(row.actual == nil ? "未知 / 只读" : "只读")").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading) }
            }
            if !model.message.isEmpty { Text(model.message).textSelection(.enabled) }
            Button("重新读取") { Task { await model.refresh() } }
        }.padding().disabled(model.busy) }.task { await model.refresh() }
        .confirmationDialog("确认更改此作用域的电源设置？", isPresented: $model.confirm) {
            Button("确认应用") { if let choice = model.selection { Task { await model.apply(choice) } } }
            Button("取消", role: .cancel) { model.selection = nil }
        } message: { Text("仅更改上方所选项目。写入前记录 journal，写后从 daemon 独立读取。") }
    }
}
