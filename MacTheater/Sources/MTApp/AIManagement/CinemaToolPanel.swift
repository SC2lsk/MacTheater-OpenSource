// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import M11AI

@MainActor final class CinemaToolSettings: ObservableObject {
    private static let key = "ai.tools.disabled.v1"
    @Published private var disabled = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    @Published var filter = ""
    @Published var tool = CinemaTool.appState
    @Published var arguments = "{}"
    @Published var result = ""
    func enabled(_ tool: CinemaTool) -> Bool { !disabled.contains(tool.rawValue) }
    func set(_ tool: CinemaTool, enabled: Bool) {
        if enabled { disabled.remove(tool.rawValue) } else { disabled.insert(tool.rawValue) }
        UserDefaults.standard.set(disabled.sorted(), forKey: Self.key)
        result = ""
    }
    func preview() {
        do {
            let summary = try tool.preview(arguments: arguments)
            result = (enabled(tool) ? "参数有效（仅预演，不执行）：" : "工具已停用：") + summary
        } catch { result = "参数无效，未执行。" }
    }
}

struct CinemaToolPanel: View {
    @ObservedObject var model: CinemaToolSettings
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("1.5.0 全授权：所有工具默认启用；停用后本机与手机都不会向模型提供该工具，重新启用即恢复。")
            TextField("搜索工具", text: $model.filter)
            ForEach(CinemaTool.allCases.filter { model.filter.isEmpty || ($0.description + $0.rawValue).localizedCaseInsensitiveContains(model.filter) }, id: \.self) { tool in
                HStack {
                    Toggle(tool.rawValue, isOn: Binding(get: { model.enabled(tool) }, set: { model.set(tool, enabled: $0) }))
                    Spacer(); Text(tool.risk).foregroundStyle(.secondary)
                    Button("预演") { model.tool = tool; model.arguments = tool.exampleArguments; model.result = "" }
                }.help(tool.description)
            }
            Divider()
            Text("参数预演 · \(model.tool.rawValue)").bold()
            Text(model.tool.description)
            Text(verbatim: model.tool.schemaPreview).font(.caption.monospaced()).textSelection(.enabled)
            HStack {
                TextField("JSON 参数", text: $model.arguments)
                Button("仅校验，不执行") { model.preview() }
            }
            Text(model.result).foregroundStyle(.secondary)
        }.textFieldStyle(.roundedBorder).padding(.vertical, 10)
    }
}
