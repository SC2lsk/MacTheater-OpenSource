// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import M11AI

@MainActor final class PromptEditorModel: ObservableObject {
    private let directory: URL
    @Published private(set) var catalog: PromptCatalog?
    @Published private(set) var selected: UUID?
    @Published var name = ""
    @Published var text = ""
    @Published var enabled = false
    @Published var history: Int?
    @Published var confirmRestore = false
    @Published var feedback = ""
    /// Editable system prompt draft. Sent as the first system message of every request.
    @Published var systemPrompt = PromptTemplate.defaultSystem
    /// Last successfully saved (or built-in default) system prompt. Unsaved drafts never reach a request.
    @Published private(set) var savedSystemPrompt = PromptTemplate.defaultSystem
    @Published private(set) var systemPromptStatus = ""

    init(directory: URL) {
        self.directory = directory
        reload()
    }
    var current: PromptCatalog.Entry? { catalog?.entries.first { $0.id == selected } }
    var previous: PromptCatalog.Revision? { current?.versions.first { $0.number == history } }
    var hasChanges: Bool {
        guard let latest = current?.latest else { return !name.isEmpty || !text.isEmpty || enabled }
        return latest.name != name || latest.text != text || latest.enabled != enabled
    }
    /// True while the system prompt editor differs from the last saved value.
    var hasSystemPromptChanges: Bool { systemPrompt != savedSystemPrompt }
    /// Short UI badge: an unsaved draft takes precedence over the last save status.
    var systemPromptBadge: String { hasSystemPromptChanges ? "已修改，未保存" : systemPromptStatus }

    func reload() {
        do {
            let loaded = try PromptCatalog(directory: directory)
            catalog = loaded
            select(loaded.entries.first?.id)
        } catch { catalog = nil; report(error) }
        loadSystemPrompt()
    }
    private func loadSystemPrompt() {
        do {
            let loaded = try SystemPromptStore(directory: directory).load()
            savedSystemPrompt = loaded
            systemPrompt = loaded
            systemPromptStatus = loaded == PromptTemplate.defaultSystem
                ? "正在使用默认系统提示词。"
                : "已载入已保存的自定义系统提示词。"
        } catch {
            // Never break the AI page because of a bad file: fall back to the built-in default
            // and leave the unreadable file untouched (`saveSystemPrompt` overwrites on purpose).
            savedSystemPrompt = PromptTemplate.defaultSystem
            systemPrompt = PromptTemplate.defaultSystem
            systemPromptStatus = "系统提示词文件不可用，已回退默认（未覆盖原文件）："
                + (error as? PromptIssue ?? .storage).localizedDescription
        }
    }
    func select(_ id: UUID?) {
        selected = id
        let version = current?.latest
        name = version?.name ?? ""; text = version?.text ?? ""; enabled = version?.enabled ?? false
        history = current?.versions.dropLast().last?.number
        feedback = ""; confirmRestore = false
    }
    private func report(_ error: Error) { feedback = (error as? PromptIssue ?? .storage).localizedDescription }
    func save() {
        guard var next = catalog else { return }
        do {
            let id = try next.save(id: selected, name: name, text: text, enabled: enabled)
            catalog = next; select(id)
            feedback = enabled ? "已保存，下一轮开始发送此模板。" : "已保存，当前停用。"
        } catch { report(error) }
    }
    func duplicate() {
        guard var next = catalog, let id = selected, !hasChanges else { return }
        do {
            let copy = try next.duplicate(id)
            catalog = next; select(copy); feedback = "已创建停用的副本。"
        } catch { report(error) }
    }
    func restore() {
        guard var next = catalog, let id = selected, let history, !hasChanges else { return }
        do {
            try next.restore(id, version: history)
            catalog = next; select(id); feedback = "已从第 \(history) 版恢复并生成新版本。"
        } catch { report(error) }
    }
    /// Validates and atomically saves the edited system prompt. It takes effect on the next turn.
    func saveSystemPrompt() {
        do {
            try SystemPromptStore(directory: directory).save(systemPrompt)
            savedSystemPrompt = systemPrompt
            systemPromptStatus = "已保存系统提示词，下一轮生效。"
        } catch {
            systemPromptStatus = "未保存：" + (error as? PromptIssue ?? .storage).localizedDescription
        }
    }
    /// Drops the stored override (if any) and restores the built-in default immediately.
    func resetSystemPrompt() {
        do {
            let restored = try SystemPromptStore(directory: directory).reset()
            savedSystemPrompt = restored
            systemPrompt = restored
            systemPromptStatus = "已恢复默认系统提示词，下一轮生效。"
        } catch {
            systemPromptStatus = "恢复默认失败：" + (error as? PromptIssue ?? .storage).localizedDescription
        }
    }
    /// The system prompt for the next request: only the saved value (or the built-in default),
    /// never an unsaved draft.
    func systemPromptForTurn() -> String { savedSystemPrompt }
    var preview: String {
        do { return try PromptTemplate.render(text, PromptContext(route: "home", tools: [.appState, .playback], isPhone: false)) }
        catch { return (error as? PromptIssue ?? .storage).localizedDescription }
    }
    /// Only saved, enabled template text. The host always supplies its own immutable safety layer.
    func rendered(route: String, tools: Set<CinemaTool>, isPhone: Bool) throws -> String {
        guard let catalog else { throw PromptIssue.storage }
        return try catalog.rendered(PromptContext(route: route, tools: tools, isPhone: isPhone))
    }
    func rendered() throws -> String { try rendered(route: "unknown", tools: [], isPhone: false) }
}

struct PromptEditor: View {
    @ObservedObject var model: PromptEditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            systemPromptSection
            Divider()
            templateSection
        }
    }

    private var systemPromptSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("系统提示词（可编辑）· 保存后下一轮生效").font(.headline)
            Text("每轮请求的第一条 system 消息。默认文本已写明全授权范围、29 个工具（含 NAS + 已授权本地目录优先搜索/播放、NAS 文件模糊搜索、高置信度直接播放/无高置信度才 B 站、浏览器搜索/播放全屏、模拟手柄按键、主屏卡片固定、128k 上下文/压缩与唤醒调度）的用途和“先查状态、以本机回读为准”的操作规范，可自行改写。空白、超过 16 KiB 或含控制字符（换行/Tab 除外）的文本无法保存；不要填写密钥、密码或个人资料。")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $model.systemPrompt)
                .frame(minHeight: 160, maxHeight: 220)
                .font(.body.monospaced())
                .accessibilityLabel("系统提示词")
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.4)))
            HStack {
                Button("保存系统提示词") { model.saveSystemPrompt() }.disabled(!model.hasSystemPromptChanges)
                Button("恢复默认") { model.resetSystemPrompt() }
                Spacer()
                Text("\(model.systemPrompt.utf8.count) / 16384 字节").font(.caption).foregroundStyle(.secondary)
            }
            if !model.systemPromptBadge.isEmpty {
                Text(verbatim: model.systemPromptBadge).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var templateSection: some View {
        DisclosureGroup("提示词模板 · \(model.catalog?.entries.filter { $0.latest.enabled }.count ?? 0) 份启用") {
            VStack(alignment: .leading, spacing: 10) {
                Text("启用的模板按创建顺序随每轮请求发送至模型，作为“用户偏好”附在系统提示词之后，不能授予工具权限。不要填写密钥、密码或个人资料。保存后才生效。")
                    .font(.callout).foregroundStyle(.orange)
                HStack {
                    Menu(model.current?.latest.name ?? "新模板") {
                        ForEach(model.catalog?.entries ?? []) { entry in
                            Button((entry.latest.enabled ? "启用 · " : "停用 · ") + entry.latest.name) { model.select(entry.id) }
                        }
                    }.disabled(model.hasChanges)
                    Button("新建") { model.select(nil) }.disabled(model.hasChanges || model.catalog == nil)
                    Button("复制") { model.duplicate() }.disabled(model.current == nil || model.hasChanges)
                    Button("重新载入") { model.reload() }.disabled(model.hasChanges || model.hasSystemPromptChanges)
                }
                if model.catalog != nil {
                    HStack {
                        TextField("模板名称", text: $model.name).textFieldStyle(.roundedBorder)
                        Toggle("启用", isOn: $model.enabled)
                    }
                    TextEditor(text: $model.text).frame(minHeight: 96, maxHeight: 200).font(.body.monospaced())
                        .accessibilityLabel("模板正文").overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.4)))
                    Text("变量：{{route}} 页面 · {{tools}} 本轮工具 · {{device}} 本机或手机 · {{time}} UTC 时间")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("保存为新版本") { model.save() }.disabled(!model.hasChanges)
                        Button("放弃草稿") { model.select(model.selected) }.disabled(!model.hasChanges)
                        Spacer(); Text("\(model.text.utf8.count) / 4096 字节").font(.caption)
                    }
                    DisclosureGroup("草稿预览 · 示例：首页、本机、两项只读工具") {
                        Text(verbatim: model.preview).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let entry = model.current, entry.versions.count > 1 { versions(entry) }
                }
                if !model.feedback.isEmpty { Text(verbatim: model.feedback).font(.callout) }
            }.padding(.vertical, 10)
        }
    }
    private func versions(_ entry: PromptCatalog.Entry) -> some View {
        DisclosureGroup("比较与恢复 · 当前第 \(entry.latest.number) 版") {
            VStack(alignment: .leading) {
                Picker("历史版本", selection: $model.history) {
                    ForEach(Array(entry.versions.dropLast().reversed()), id: \.number) { item in
                        Text("第 \(item.number) 版 · \(item.date.formatted())").tag(Optional(item.number))
                    }
                }
                if let old = model.previous {
                    HStack(alignment: .top) { revision(old); Divider(); revision(entry.latest) }
                    Button("恢复第 \(old.number) 版…") { model.confirmRestore = true }.disabled(model.hasChanges)
                        .alert("恢复模板及启用状态？", isPresented: $model.confirmRestore) {
                            Button("恢复") { model.restore() }; Button("取消", role: .cancel) {}
                        } message: { Text("将生成新版本，保留全部历史。恢复后模板将\(old.enabled ? "启用" : "停用")。") }
                }
            }
        }
    }
    private func revision(_ item: PromptCatalog.Revision) -> some View {
        VStack(alignment: .leading) {
            Text(verbatim: "v\(item.number) · \(item.name) · \(item.enabled ? "启用" : "停用")").bold()
            Text(verbatim: item.text).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
