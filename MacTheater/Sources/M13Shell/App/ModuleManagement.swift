// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Presentation-only rows. The host owns package identity, trust decisions and mutations.
@MainActor public struct MTManagementRow: Identifiable {
    public let id, title, detail: String
    public let action: @MainActor () async throws -> Void
    public init(_ id: String, _ title: String, detail: String = "", action: @escaping @MainActor () async throws -> Void) {
        self.id = id; self.title = title; self.detail = detail; self.action = action
    }
}
@MainActor public final class MTModulePanel: ObservableObject {
    @Published public private(set) var rows: [MTManagementRow] = []
    @Published public private(set) var summary = "尚未扫描"
    @Published public private(set) var detail = ""
    @Published public private(set) var busy = false
    @Published public private(set) var focus = 0
    public var refresh: (@MainActor () async throws -> Void)?
    public var back: (@MainActor () async throws -> Void)?
    private var task: Task<Void,Never>?
    private var generation = UUID()
    public init() {}
    public func cancel() { generation = UUID(); task?.cancel(); task = nil; busy = false }
    public func display(_ summary: String, detail: String = "", rows: [MTManagementRow], back: (@MainActor () async throws -> Void)? = nil) {
        guard !Task.isCancelled else { return }; self.summary = summary; self.detail = detail; self.rows = rows; self.back = back; focus = 0
    }
    public func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }; busy = true
        let token = UUID(); generation = token
        task = Task { [weak self] in
            defer { if self?.generation == token { self?.busy = false; self?.task = nil } }
            do { try Task.checkCancellation(); try await work() }
            catch { if !Task.isCancelled, self?.generation == token { self?.detail = "操作未完成：\(error.localizedDescription)" } }
        }
    }
    public func reload() { if let refresh { perform(refresh) } }
    func move(_ delta: Int) { if !busy { focus = min(max(0, rows.count - 1), max(0, focus + delta)) } }
    func choose(_ index: Int) { guard !busy, rows.indices.contains(index) else { return }; focus = index; perform(rows[index].action) }
}
@MainActor public struct MTModulePanelView: View {
    @ObservedObject private var model: MTModulePanel
    private let large: Bool
    public init(_ model: MTModulePanel, large: Bool = false) { self.model = model; self.large = large }
    public var body: some View {
        ScrollViewReader { reader in ScrollView {
            VStack(alignment: .leading, spacing: large ? 16 : 10) {
                Text("模块管理").font(.largeTitle.bold())
                Text(model.summary).font(.headline)
                if !model.detail.isEmpty { Text(verbatim: model.detail).textSelection(.enabled) }
                if model.busy { HStack { ProgressView("正在处理…").controlSize(.small); Button("停止等待",action:model.cancel) } }
                ForEach(Array(model.rows.enumerated()), id: \.element.id) { i, row in
                    Button { model.choose(i) } label: { VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: row.title).font(large ? .title2.bold() : .headline)
                        if !row.detail.isEmpty { Text(verbatim: row.detail).font(large ? .title3 : .body) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8) }
                    .disabled(model.busy).id(i).overlay { if large && i == model.focus { RoundedRectangle(cornerRadius: 6).stroke(.mint, lineWidth: 3).allowsHitTesting(false) } }
                }
            }.padding(large ? 44 : 16).frame(maxWidth: .infinity, alignment: .leading)
        }.onChange(of: model.focus) { _, i in reader.scrollTo(i) } }
    }
}
