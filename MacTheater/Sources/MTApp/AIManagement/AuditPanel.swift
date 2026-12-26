// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import M11AI

private extension AIAudit.Event {
    var title: String {
        switch self {
        case .requested: "收到请求"
        case .intent: "执行意图"
        case .verified: "已回读"
        case .failed: "失败"
        case .cancelled: "取消"
        case .finished: "完成"
        case .denied: "拒绝"
        }
    }
}

struct AuditPanel: View {
    let audit: AIAudit
    @StateObject private var model = Filter()
    private final class Filter: ObservableObject {
        @Published var session = ""
        @Published var tool: CinemaTool?
        @Published var event: AIAudit.Event?
        @Published var rows: [AIAudit.Row] = []
        @Published var message = ""
        @Published var generation = UUID()
    }
    var body: some View {
        DisclosureGroup("审计记录 · 最近 30 天") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField("会话 UUID（留空为全部）", text: $model.session).textFieldStyle(.roundedBorder)
                    Button("查询 / 刷新") { model.generation = UUID() }
                    Button("重置") {
                        model.session = ""; model.tool = nil; model.event = nil; model.generation = UUID()
                    }
                }
                HStack {
                    Picker("工具", selection: $model.tool) {
                        Text("全部").tag(CinemaTool?.none)
                        ForEach(CinemaTool.allCases, id: \.self) { item in Text(verbatim: item.rawValue).tag(Optional(item)) }
                    }
                    Picker("结果", selection: $model.event) {
                        Text("全部").tag(AIAudit.Event?.none)
                        ForEach(AIAudit.Event.allCases, id: \.self) { item in Text(item.title).tag(Optional(item)) }
                    }
                }
                Text(model.message).font(.callout).foregroundStyle(.secondary)
                ForEach(model.rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(row.date.formatted(date: .abbreviated, time: .standard))
                            Text(verbatim: row.tool ?? "对话"); Spacer(); Text(row.event.title).bold()
                        }
                        HStack {
                            Text(verbatim: "会话 \(row.session.uuidString)").textSelection(.enabled)
                            Button("只看此会话") { model.session = row.session.uuidString; model.generation = UUID() }
                        }.font(.caption)
                        Text(verbatim: "设备 \(row.device.uuidString.prefix(8)) · 请求 \(row.request.uuidString.prefix(8))").font(.caption).foregroundStyle(.secondary)
                    }
                    Divider()
                }
            }.padding(.vertical, 10)
            .onChange(of: model.tool) { _,_ in model.generation = UUID() }
            .onChange(of: model.event) { _,_ in model.generation = UUID() }
            .task(id: model.generation) {
                let query = model.session.trimmingCharacters(in: .whitespacesAndNewlines)
                let id = UUID(uuidString: query)
                model.rows = []
                guard query.isEmpty || id != nil else { model.message = "请填写完整会话 UUID。"; return }
                do {
                    let rows = try await audit.query(session: id, tool: model.tool, event: model.event)
                    guard !Task.isCancelled else { return }
                    model.rows = rows
                    model.message = rows.isEmpty ? "没有匹配记录。" : "显示最近 \(rows.count) 条匹配记录，最多 100 条。仅记录元数据。"
                } catch { if !Task.isCancelled { model.message = "无法读取审计记录，请检查目录权限。" } }
            }
        }
    }
}
