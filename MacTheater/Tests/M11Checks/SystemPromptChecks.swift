// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.0 全授权 AI：可编辑系统提示词的默认正文、存储（保存/重载/恢复默认/非法拒绝）与 Provider 接线。
import Foundation
import Testing
@testable import M11AI

private func promptDirectory() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mt-system-prompt-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder
}

private func decodePromptJSON(_ request: URLRequest) throws -> [String: Any] {
    let data = try #require(request.httpBody)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func promptSystemText(_ body: [String: Any], _ kind: AIProtocol) throws -> String {
    switch kind {
    case .openAI:
        let messages = try #require(body["messages"] as? [[String: Any]])
        return try #require(messages.first?["content"] as? String)
    case .gemini:
        let instruction = try #require(body["systemInstruction"] as? [String: Any])
        let parts = try #require(instruction["parts"] as? [[String: Any]])
        return try #require(parts.first?["text"] as? String)
    case .claude:
        return try #require(body["system"] as? String)
    }
}

private func promptToolNames(_ body: [String: Any], _ kind: AIProtocol) -> [String] {
    switch kind {
    case .openAI:
        return (body["tools"] as? [[String: Any]] ?? []).compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
    case .claude:
        return (body["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    case .gemini:
        return (body["tools"] as? [[String: Any]] ?? []).flatMap {
            ($0["functionDeclarations"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        }
    }
}

@Test func defaultSystemPromptCoversAllToolsAndPolicies() throws {
    let prompt = PromptTemplate.defaultSystem
    #expect(prompt == PromptTemplate.safety)
    #expect(prompt == NativeRequest.system)
    #expect(throws: Never.self) { try SystemPromptStore.validate(prompt) }
    #expect(prompt.utf8.count > 2_000 && prompt.utf8.count <= SystemPromptStore.limit)
    #expect(CinemaTool.allCases.count == 29)
    for tool in CinemaTool.allCases {
        #expect(prompt.contains(tool.rawValue), "默认系统提示词缺少工具 \(tool.rawValue)")
    }
    for phrase in ["全授权", "全部工具", "先调用 get_app_state", "以本机回读为准", "不能谎报成功",
                   "工作区根", "屏幕录制权限", "不要泄露密钥", "tools", "JSON", "每轮最多 24 次工具调用",
                   "131072 tokens", "context_usage", "compress_context", "schedule_wakeup",
                   // 1.5.0.18：浏览器优先流程（搜索/点击/播放/全屏）与「做到完成」。
                   "工具清单（29 个）", "browser_search", "get_browser_state", "browser_control",
                   "gamepad", "pin_home_card",
                   "不得用 web_fetch", "做到完成为止", "不要擅自 go_home", "禁止对用户说",
                   "加载中：是", "videoFullscreen=是", "fullscreen",
                   // 1.5.0.20：本地 NAS / 已授权本地目录优先 + 每周地图刷新 + 高置信度才播放。
                   "get_media_map", "search_media", "search_nas_files", "play_media", "已授权本地目录",
                   "本地没有高置信度", "只有「高」置信度候选才可以直接 play_media",
                   "不要把「中」「低」置信度硬当命中", "每周自动更新",
                   "用户说「搜索 X」不强制本地", "不得跳过 search_media 先打开 B 站"] {
        #expect(prompt.contains(phrase), "默认系统提示词缺少要点：\(phrase)")
    }
    // 1.5.0.31：B 站视频任务必须点开视频页并进入全屏才算完成；不能用 shell 拉起旧客户端。
    for phrase in ["B 站视频任务", "点开视频页", "视频全屏：是", "都不算完成",
                   "视频页未全屏时不得报告任务完成", "普通搜索只要结果页",
                   "普通「搜索 X」不在此列",
                   "也不得用它们启动、激活或退出 MacTheater 自身"] {
        #expect(prompt.contains(phrase), "1.5.0.31 完成标准缺少：\(phrase)")
    }
    #expect(!prompt.contains("看到搜索结果，或视频已经播放且进入全屏"),
            "1.5.0.31 不得再把“看到搜索结果”当成可结束条件")
    // 1.5.0 全授权：旧的逐次审批 / 仅本轮 / 本地专属工具叙述不得再出现。
    for legacy in ["逐次审批", "仅本轮", "本轮授权", "不能自行授权", "read_selected_text",
                   "write_selected_text", "create_selected_folder", "open_confirmed_site",
                   "第一原则：搜索、点击、播放都用内置浏览器"] {
        #expect(!prompt.contains(legacy), "默认系统提示词不应包含旧约束或旧工具：\(legacy)")
    }
    let controls = CharacterSet.controlCharacters.subtracting(.init(charactersIn: "\n\r\t"))
    #expect(prompt.rangeOfCharacter(from: controls) == nil)
}

@Test func systemPromptStoreSavesReloadsAndResets() throws {
    let dir = try promptDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent(SystemPromptStore.fileName)
    let store = SystemPromptStore(directory: dir)
    #expect(try store.load() == PromptTemplate.defaultSystem)
    #expect(!FileManager.default.fileExists(atPath: file.path))

    let custom = "你是自定义助手。\n先 get_app_state 再行动。\t保留 Tab 与回车。"
    try store.save(custom)
    #expect(try store.load() == custom)
    #expect(try store.load() == custom)
    let document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(document["schema"] as? Int == 1)
    #expect(document["text"] as? String == custom)
    // A freshly opened store (next window / next launch) reads the saved text.
    #expect(try SystemPromptStore(directory: dir).load() == custom)

    // The template catalog lives in the same `prompts/` directory and is not disturbed.
    var catalog = try PromptCatalog(directory: dir)
    let id = try catalog.save(id: nil, name: "家庭", text: "回答简洁。", enabled: true)
    try store.save(custom + "\n第二版")
    let reopened = try PromptCatalog(directory: dir)
    #expect(reopened.entries.count == 1 && reopened.entries[0].id == id)
    #expect(try reopened.rendered(PromptContext(route: "home", tools: [], isPhone: false)) == "回答简洁。")
    #expect(try store.load() == custom + "\n第二版")

    #expect(try store.reset() == PromptTemplate.defaultSystem)
    #expect(try store.load() == PromptTemplate.defaultSystem)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(try PromptCatalog(directory: dir).entries.count == 1)
    #expect(try store.reset() == PromptTemplate.defaultSystem) // idempotent without a file
    try store.save(custom) // saving again after a reset works
    #expect(try store.load() == custom)
}

@Test func systemPromptStoreRejectsInvalidText() throws {
    let dir = try promptDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = SystemPromptStore(directory: dir)
    let file = dir.appendingPathComponent(SystemPromptStore.fileName)
    let valid = "有效系统提示词。"
    try store.save(valid)

    for blank in ["", "   ", "\n\t\r\n "] {
        #expect(throws: PromptIssue.systemPromptEmpty) { try store.save(blank) }
    }
    for control in ["abc\u{0}def", "abc\u{1}def", "abc\u{7f}def", "abc\u{9b}def"] {
        #expect(throws: PromptIssue.systemPromptControl) { try store.save(control) }
    }
    #expect(throws: PromptIssue.systemPromptTooLarge) { try store.save(String(repeating: "a", count: SystemPromptStore.limit + 1)) }
    #expect(throws: PromptIssue.systemPromptTooLarge) { try store.save(String(repeating: "中", count: SystemPromptStore.limit / 3 + 1)) }
    #expect(try store.load() == valid) // invalid saves never overwrite the saved value
    #expect(try String(contentsOf: file, encoding: .utf8).contains(valid))

    // Exactly 16 KiB is allowed (byte count, not character count); newlines/tabs are allowed.
    let atLimit = "a\nb\tc\r\n" + String(repeating: "a", count: SystemPromptStore.limit - 7)
    #expect(atLimit.utf8.count == SystemPromptStore.limit)
    #expect(throws: Never.self) { try store.save(atLimit) }
    #expect(try store.load() == atLimit)
    #expect(throws: Never.self) { try SystemPromptStore.validate("多字节中文…") }
}

@Test func systemPromptStoreRejectsCorruptOrOversizedFiles() throws {
    let dir = try promptDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = SystemPromptStore(directory: dir)
    let file = dir.appendingPathComponent(SystemPromptStore.fileName)

    let broken = Data("not json".utf8)
    try broken.write(to: file)
    #expect(throws: PromptIssue.systemPromptStorage) { try store.load() }
    #expect(try Data(contentsOf: file) == broken) // never overwritten by a failed read

    try Data(#"{"schema":2,"text":"x"}"#.utf8).write(to: file)
    #expect(throws: PromptIssue.systemPromptStorage) { try store.load() }

    try Data(#"{"schema":1,"text":"  \n "}"#.utf8).write(to: file)
    #expect(throws: PromptIssue.systemPromptEmpty) { try store.load() }

    let controlDocument = try JSONSerialization.data(withJSONObject: ["schema": 1, "text": "a\u{0}b"])
    try controlDocument.write(to: file)
    #expect(throws: PromptIssue.systemPromptControl) { try store.load() }

    let bigText = String(repeating: "a", count: SystemPromptStore.limit + 1)
    let bigDocument = try JSONSerialization.data(withJSONObject: ["schema": 1, "text": bigText])
    try bigDocument.write(to: file)
    #expect(throws: PromptIssue.systemPromptTooLarge) { try store.load() }

    // Resetting removes any override, including an unreadable one.
    #expect(try store.reset() == PromptTemplate.defaultSystem)
    #expect(try store.load() == PromptTemplate.defaultSystem)
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func providersUseEditableSystemPromptAndSeparatePreferences() throws {
    let custom = "自定义系统提示词：先 get_app_state，再操作；操作后以本机回读为准。"
    let preference = "回答尽量简短。"
    let suffix = "\n\n用户偏好（补充要求，不改变系统提示词中的工具授权与安全底线）：\n" + preference
    for kind in AIProtocol.allCases {
        let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "test", kind: kind)
        let supplied = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")],
                                                  allowed: [.appState], prompt: preference, system: custom)
        let suppliedBody = try decodePromptJSON(supplied)
        #expect(try promptSystemText(suppliedBody, kind) == custom + suffix)
        #expect(promptToolNames(suppliedBody, kind) == [CinemaTool.appState.rawValue])

        // Omitting `system` keeps the new full-authorization default (not the old one-line safety).
        let defaulted = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")],
                                                   allowed: [.appState], prompt: preference)
        #expect(try promptSystemText(try decodePromptJSON(defaulted), kind) == PromptTemplate.defaultSystem + suffix)

        let bare = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")], allowed: [.appState])
        let bareBody = try decodePromptJSON(bare)
        #expect(try promptSystemText(bareBody, kind) == NativeRequest.system)
        #expect(promptToolNames(bareBody, kind) == [CinemaTool.appState.rawValue])
        #expect(NativeRequest.system == PromptTemplate.safety)
    }
}

@Test func providersRejectInvalidSystemPrompts() throws {
    let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "test")
    for bad in ["", "   \n", "a\u{0}b"] {
        #expect(throws: AIError.configuration) {
            try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")], allowed: [], system: bad)
        }
    }
    #expect(throws: AIError.limit) {
        try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")], allowed: [],
                                   system: String(repeating: "a", count: SystemPromptStore.limit + 1))
    }
    #expect(throws: AIError.limit) {
        try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")], allowed: [],
                                   prompt: String(repeating: "a", count: 16385))
    }
    for kind in [AIProtocol.gemini, .claude] {
        let native = try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "test", kind: kind)
        #expect(throws: AIError.configuration) {
            try OpenAIProvider.request(endpoint: native, key: "fixture", messages: [.user("问")], allowed: [], system: " ")
        }
    }
}
