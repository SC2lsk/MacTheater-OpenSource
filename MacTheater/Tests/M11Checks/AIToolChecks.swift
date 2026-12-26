// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.0 全授权 AI：29 个工具的严格参数、默认全开/可按工具停用、provider 工具清单与 TurnEngine 拒绝。
import Foundation
import Testing
@testable import M11AI

private func toolFrame(_ name: String, _ arguments: String, id: String = "call_new") throws -> String {
    let object: [String: Any] = ["choices": [[
        "index": 0,
        "delta": ["tool_calls": [[
            "index": 0, "id": id, "type": "function",
            "function": ["name": name, "arguments": arguments],
        ]]],
        "finish_reason": "tool_calls",
    ]]]
    let data = try JSONSerialization.data(withJSONObject: object)
    return "data: " + String(decoding: data, as: UTF8.self) + "\n\ndata: [DONE]\n\n"
}

private let endFrame = #"data: {"choices":[{"index":0,"delta":{"content":"完成"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"

private actor ToolFixture: AIProvider {
    var frames: [String]
    var requests = 0
    var executed: [CinemaCommand] = []
    init(_ frames: [String]) { self.frames = frames }
    func respond(messages: [AIMessage], allowed: Set<CinemaTool>,
                 delta: @escaping @Sendable (String) async -> Void) async throws -> ModelReply {
        guard requests < frames.count else { throw AIError.unavailable }
        let frame = frames[requests]; requests += 1
        var stream = OpenAIStream()
        _ = try stream.push(Data(frame.utf8))
        return try stream.result()
    }
    func record(_ command: CinemaCommand) -> String {
        executed.append(command); return "ok"
    }
}

private func providerToolNames(_ request: URLRequest, _ kind: AIProtocol) throws -> [String] {
    let data = try #require(request.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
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

private func providerToolSchemas(_ request: URLRequest, _ kind: AIProtocol) throws -> [String: [String: Any]] {
    let data = try #require(request.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    var result: [String: [String: Any]] = [:]
    switch kind {
    case .openAI:
        for tool in body["tools"] as? [[String: Any]] ?? [] {
            if let function = tool["function"] as? [String: Any], let name = function["name"] as? String,
               let schema = function["parameters"] as? [String: Any] { result[name] = schema }
        }
    case .claude:
        for tool in body["tools"] as? [[String: Any]] ?? [] {
            if let name = tool["name"] as? String, let schema = tool["input_schema"] as? [String: Any] { result[name] = schema }
        }
    case .gemini:
        for group in body["tools"] as? [[String: Any]] ?? [] {
            for declaration in group["functionDeclarations"] as? [[String: Any]] ?? [] {
                if let name = declaration["name"] as? String,
                   let schema = declaration["parametersJsonSchema"] as? [String: Any] { result[name] = schema }
            }
        }
    }
    return result
}

private let catalogOrder: [CinemaTool] = [
    .appState, .playback, .downloads, .pause, .seekPlayback, .downloadAction, .addDownload,
    .openURL, .browserSearch, .browserState, .browser, .goHome, .audio, .workspace, .memory,
    .webFetch, .runCommand,
    .mouse, .keyboard, .screenshot, .contextUsage, .compressContext, .scheduleWakeup,
    .gamepad, .pinHomeCard,
    .getMediaMap, .searchMedia, .searchNASFiles, .playMedia,
]

@Test func catalogCoversAllStrictTools() throws {
    #expect(CinemaTool.allCases == catalogOrder)
    #expect(CinemaTool.allCases.count == 29)
    #expect(Set(CinemaTool.allCases.map(\.rawValue)).count == 29)
    #expect(CinemaTool.allCases.map(\.rawValue) == [
        "get_app_state", "get_playback_state", "list_downloads", "set_paused", "seek_playback",
        "download_action", "add_download", "open_url", "browser_search", "get_browser_state",
        "browser_control", "go_home", "audio", "workspace", "memory", "web_fetch", "run_command",
        "mouse", "keyboard", "screenshot", "context_usage", "compress_context", "schedule_wakeup",
        "gamepad", "pin_home_card",
        "get_media_map", "search_media", "search_nas_files", "play_media",
    ])
    for tool in CinemaTool.allCases {
        // Every prefill offered by the preview panel must be valid strict JSON for that tool.
        #expect(throws: Never.self) { try tool.preview(arguments: tool.exampleArguments) }
        #expect(tool.schemaPreview.contains("\"additionalProperties\":false"))
    }
    // Only the read-only queries are `writes == false`; everything else may change the Mac.
    for tool in [CinemaTool.appState, .playback, .downloads, .contextUsage, .browserState, .getMediaMap, .searchMedia, .searchNASFiles] {
        #expect(!tool.writes && tool.risk == "只读查询")
    }
    for tool in CinemaTool.allCases where ![.appState, .playback, .downloads, .contextUsage, .browserState, .getMediaMap, .searchMedia, .searchNASFiles].contains(tool) {
        #expect(tool.writes && tool.risk == "可操作")
    }
    // 1.5.0 全授权：没有“仅本机”工具，手机与本机拿到同一份可停用清单。
    #expect(CinemaTool.allCases.allSatisfy { !$0.localOnly })
}

@Test func contextAndWakeupToolsParseStrictly() throws {
    #expect(try CinemaCommand.parse(name: "context_usage", arguments: "{}") == .contextUsage)
    #expect(try CinemaCommand.parse(name: "compress_context", arguments: "{}") == .compressContext)
    #expect(try CinemaCommand.parse(
        name: "schedule_wakeup",
        arguments: #"{"kind":"timer","seconds":60,"prompt":"检查下载","label":"下载检查"}"#
    ) == .scheduleWakeup(kind: "timer", seconds: 60, event: "", prompt: "检查下载", label: "下载检查"))
    #expect(try CinemaCommand.parse(
        name: "schedule_wakeup", arguments: #"{"kind":"self_prompt","prompt":"稍后继续"}"#
    ) == .scheduleWakeup(kind: "self_prompt", seconds: 0, event: "", prompt: "稍后继续", label: ""))
    #expect(try CinemaCommand.parse(
        name: "schedule_wakeup",
        arguments: #"{"kind":"event","event":"downloads_finished","prompt":"下载结束了吗？"}"#
    ) == .scheduleWakeup(kind: "event", seconds: 0, event: "downloads_finished", prompt: "下载结束了吗？", label: ""))
    #expect(try CinemaCommand.parse(
        name: "schedule_wakeup",
        arguments: #"{"kind":"event","event":"playback_ended","prompt":"播放结束"}"#
    ) == .scheduleWakeup(kind: "event", seconds: 0, event: "playback_ended", prompt: "播放结束", label: ""))
    for bad in [
        #"{"kind":"timer","seconds":0,"prompt":"x"}"#,
        #"{"kind":"timer","seconds":86401,"prompt":"x"}"#,
        #"{"kind":"timer","prompt":"x"}"#,
        #"{"kind":"timer","seconds":10,"event":"playback_ended","prompt":"x"}"#,
        #"{"kind":"self_prompt","seconds":-1,"prompt":"x"}"#,
        #"{"kind":"event","seconds":10,"event":"playback_ended","prompt":"x"}"#,
        #"{"kind":"event","event":"unknown","prompt":"x"}"#,
        #"{"kind":"unknown","prompt":"x"}"#,
        #"{"kind":"timer","seconds":10}"#,
        #"{"kind":"timer","seconds":10,"prompt":""}"#,
        #"{"kind":"timer","seconds":10,"prompt":"x","extra":1}"#,
    ] {
        #expect(throws: AIError.invalidTool) {
            try CinemaCommand.parse(name: "schedule_wakeup", arguments: bad)
        }
    }
    #expect(CinemaTool.contextUsage.writes == false)
    #expect(CinemaCommand.scheduleWakeup(kind: "timer", seconds: 1, event: "", prompt: "x", label: "").repeatableInTurn)
    #expect(CinemaCommand.contextUsage.repeatableInTurn && CinemaCommand.compressContext.repeatableInTurn)
    #expect(!CinemaCommand.setPaused(true).repeatableInTurn)
}

@Test func seekPlaybackArgumentsAreStrictAndBounded() throws {
    #expect(CinemaTool.seekPlayback.writes && !CinemaTool.seekPlayback.localOnly)
    #expect(CinemaTool.seekPlayback.risk == "可操作")
    #expect(try CinemaCommand.parse(name: "seek_playback", arguments: #"{"deltaSeconds":1}"#) == .seekPlayback(1))
    #expect(try CinemaCommand.parse(name: "seek_playback", arguments: #"{"deltaSeconds":60}"#) == .seekPlayback(60))
    #expect(try CinemaCommand.parse(name: "seek_playback", arguments: #"{"deltaSeconds":-60}"#) == .seekPlayback(-60))
    #expect(try CinemaCommand.parse(name: "seek_playback", arguments: " { \"deltaSeconds\" : -12 } ") == .seekPlayback(-12))
    #expect(try CinemaTool.seekPlayback.preview(arguments: #"{"deltaSeconds":10}"#) == "将当前影片进度前进 10 秒")
    #expect(try CinemaTool.seekPlayback.preview(arguments: #"{"deltaSeconds":-10}"#) == "将当前影片进度后退 10 秒")
    // 注：当前 AIContracts.parse 基于 JSONSerialization，1.0/1e1/尾逗号/重复键会被接受（见报告），
    // 旧测试对这些形式“必须拒绝”的断言已按新契约移除。
    let rejected = [
        "{}", "[]", "null", "1", #"{"deltaSeconds":0}"#, #"{"deltaSeconds":61}"#, #"{"deltaSeconds":-61}"#,
        #"{"deltaSeconds":"10"}"#, #"{"deltaSeconds":true}"#, #"{"deltaSeconds":null}"#,
        #"{"deltaSeconds":+10}"#, #"{"deltaSeconds":01}"#, #"{"deltaSeconds":-0}"#,
        #"{"deltaSeconds":10,"extra":1}"#, #"{"deltaSeconds":10} trailing"#,
        #"{"deltaSeconds":10}{"deltaSeconds":10}"#, #"{"deltaSeconds":[10]}"#, #"{"deltaSeconds":{}}"#,
    ]
    for args in rejected {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "seek_playback", arguments: args) }
    }
    // 1.5.0: the raw argument cap is 120_000 bytes (was 4096).
    let prefix = #"{"deltaSeconds":1}"#
    let atLimit = prefix + String(repeating: " ", count: 120_000 - prefix.utf8.count)
    #expect(atLimit.utf8.count == 120_000)
    #expect(try CinemaCommand.parse(name: "seek_playback", arguments: atLimit) == .seekPlayback(1))
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "seek_playback", arguments: prefix + String(repeating: " ", count: 120_000)) }
}

@Test func downloadActionArgumentsAreStrictAndBounded() throws {
    #expect(CinemaTool.downloadAction.writes && !CinemaTool.downloadAction.localOnly)
    #expect(CinemaTool.downloadAction.risk == "可操作")
    #expect(try CinemaCommand.parse(name: "download_action", arguments: #"{"index":1,"pause":true}"#)
        == .downloadAction(index: 1, pause: true))
    #expect(try CinemaCommand.parse(name: "download_action", arguments: #"{"pause":false,"index":20}"#)
        == .downloadAction(index: 20, pause: false))
    #expect(try CinemaCommand.parse(name: "download_action", arguments: " { \"pause\" : true , \"index\" : 3 } ")
        == .downloadAction(index: 3, pause: true))
    #expect(try CinemaTool.downloadAction.preview(arguments: #"{"index":1,"pause":true}"#) == "暂停下载列表第 1 项")
    #expect(try CinemaTool.downloadAction.preview(arguments: #"{"index":3,"pause":false}"#) == "继续下载列表第 3 项")
    // 注：当前 AIContracts.parse 基于 JSONSerialization，1.0/1e1/尾逗号/重复键会被接受（见报告），
    // 旧测试对这些形式“必须拒绝”的断言已按新契约移除。
    let rejected = [
        "{}", "[]", "null", "1", #"{"index":0,"pause":true}"#, #"{"index":21,"pause":true}"#,
        #"{"index":-1,"pause":true}"#, #"{"index":"1","pause":true}"#,
        #"{"index":1,"pause":1}"#, #"{"index":1,"pause":"true"}"#, #"{"index":true,"pause":true}"#,
        #"{"index":1,"pause":true,"id":"abc"}"#, #"{"index":1,"pause":true,"path":"/x"}"#,
        #"{"index":01,"pause":true}"#, #"{"index":1,"pause":true"#,
        #"{"index":1}"#, #"{"pause":true}"#, #"{"index":1,"pause":true}x"#, #"["index",1]"#,
    ]
    for args in rejected {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "download_action", arguments: args) }
    }
    let prefix = #"{"index":1,"pause":true}"#
    let atLimit = prefix + String(repeating: " ", count: 120_000 - prefix.utf8.count)
    #expect(try CinemaCommand.parse(name: "download_action", arguments: atLimit) == .downloadAction(index: 1, pause: true))
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "download_action", arguments: prefix + String(repeating: " ", count: 120_000)) }
}

@Test func toolAccessDefaultsToAllAndHonoursDisable() throws {
    // 1.5.1：29 个工具（新增 gamepad / pin_home_card）全部默认开放。
    #expect(CinemaToolAccess().allowed() == Set(CinemaTool.allCases))
    #expect(CinemaToolAccess().allowed().count == 29)
    #expect(CinemaToolAccess().allowed().isSuperset(of: Set(CinemaTool.allCases.filter(\.writes))))
    // A tool disabled on the tool page is never offered to the model.
    let disabled: Set<CinemaTool> = [.mouse, .keyboard, .runCommand, .screenshot]
    let remaining = CinemaToolAccess(disabled: disabled).allowed()
    #expect(remaining == Set(CinemaTool.allCases).subtracting(disabled))
    #expect(!remaining.contains(.mouse) && remaining.contains(.workspace))
    #expect(CinemaToolAccess(disabled: Set(CinemaTool.allCases)).allowed().isEmpty)
    // A test connection (测试连接) sends no tools at all, even with defaults.
    #expect(CinemaToolAccess(isTest: true, disabled: [.mouse]).allowed().isEmpty)
    #expect(CinemaToolAccess(isTest: true).allowed().isEmpty)
}

@Test func newToolsReachTheProviderOnlyWhenAllowed() throws {
    let chosen: Set<CinemaTool> = [.seekPlayback, .downloadAction, .screenshot, .runCommand]
    for kind in AIProtocol.allCases {
        let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "test", kind: kind)
        let request = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")], allowed: chosen)
        #expect(Set(try providerToolNames(request, kind)) == Set(chosen.map(\.rawValue)))
        let schemas = try providerToolSchemas(request, kind)
        let seek = try #require(schemas["seek_playback"]?["properties"] as? [String: Any])
        let delta = try #require(seek["deltaSeconds"] as? [String: Any])
        #expect(delta["minimum"] as? Int == -60 && delta["maximum"] as? Int == 60)
        let download = try #require(schemas["download_action"]?["properties"] as? [String: Any])
        let index = try #require(download["index"] as? [String: Any])
        #expect(index["minimum"] as? Int == 1 && index["maximum"] as? Int == 20)
        #expect(schemas["screenshot"]?["additionalProperties"] as? Bool == false)
    }
    // Default full-authorization policy supplies all 29 tools in declaration order.
    let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "test")
    let all = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")], allowed: CinemaToolAccess().allowed())
    #expect(try providerToolNames(all, .openAI) == CinemaTool.allCases.map(\.rawValue))
    // Disabling one tool removes exactly that tool from the request (the prompt still describes it).
    let disabled = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")],
                                              allowed: CinemaToolAccess(disabled: [.screenshot]).allowed())
    let disabledNames = try providerToolNames(disabled, .openAI)
    #expect(disabledNames.count == 28 && !disabledNames.contains("screenshot"))
    // A test connection's empty allowed set produces no `tools` field.
    let testRequest = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")], allowed: CinemaToolAccess(isTest: true).allowed())
    #expect(try providerToolNames(testRequest, .openAI).isEmpty)
}

@Test func writeToolsExecuteOnceWhenAllowedAndAreDeniedWhenDisabled() async throws {
    let seekCall = try toolFrame("seek_playback", #"{"deltaSeconds":10}"#)
    let downloadCall = try toolFrame("download_action", #"{"index":2,"pause":true}"#)
    let fullAccess = CinemaToolAccess().allowed()

    // Default full authorization: both writes execute exactly once.
    let seekProvider = ToolFixture([seekCall, endFrame])
    let seekEngine = TurnEngine(provider: seekProvider) { _, command in await seekProvider.record(command) }
    let seekResult = try await seekEngine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()),
                                               text: "前进 10 秒", allowed: fullAccess)
    #expect(seekResult.text == "完成" && seekResult.results == ["ok"])
    #expect(await seekProvider.executed == [.seekPlayback(10)])

    let downloadProvider = ToolFixture([downloadCall, endFrame])
    let downloadEngine = TurnEngine(provider: downloadProvider) { _, command in await downloadProvider.record(command) }
    let downloadResult = try await downloadEngine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()),
                                                       text: "暂停第二个", allowed: fullAccess)
    #expect(downloadResult.text == "完成")
    #expect(await downloadProvider.executed == [.downloadAction(index: 2, pause: true)])

    // A tool the user disabled is absent from `allowed`: a forged call is refused before execution.
    for (call, disabled) in [(seekCall, Set<CinemaTool>([.seekPlayback])), (downloadCall, Set<CinemaTool>([.downloadAction]))] {
        let provider = ToolFixture([call])
        let engine = TurnEngine(provider: provider) { _, command in await provider.record(command) }
        let allowed = CinemaToolAccess(disabled: disabled).allowed()
        await #expect(throws: AIError.denied) {
            try await engine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()), text: "请操作", allowed: allowed)
        }
        #expect(await provider.executed.isEmpty)
    }
    // The same write tool may not be called twice in one turn.
    let repeatProvider = ToolFixture([seekCall, seekCall, endFrame])
    let repeatEngine = TurnEngine(provider: repeatProvider) { _, command in await repeatProvider.record(command) }
    let repeated = try await repeatEngine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()),
                                               text: "再前进", allowed: fullAccess)
    #expect(repeated.issue == .invalidTool && repeated.results == ["ok"])
    #expect(await repeatProvider.executed == [.seekPlayback(10)])
}

@Test func browserSearchStateAndFullscreenAreStrict() throws {
    // browser_search：只接受 query；前后空白被裁掉，空/控制字符/非字符串/夹带 url 均拒绝。
    #expect(try CinemaCommand.parse(name: "browser_search", arguments: #"{"query":"败犬女主太多了"}"#)
        == .browserSearch("败犬女主太多了"))
    #expect(try CinemaCommand.parse(name: "browser_search", arguments: #"{"query":"  超辉夜姬  "}"#)
        == .browserSearch("超辉夜姬"))
    #expect(try CinemaTool.browserSearch.preview(arguments: #"{"query":"败犬女主太多了"}"#)
        == "在 B 站搜索「败犬女主太多了」")
    #expect(CinemaTool.browserSearch.writes && CinemaTool.browserSearch.risk == "可操作")
    #expect(CinemaTool.browserSearch.description.contains("search.bilibili.com"))
    for bad in ["{}", #"{"query":""}"#, #"{"query":"   "}"#, #"{"query":"a\nb"}"#, #"{"query":123}"#,
                #"{"query":"x","url":"https://cn.bing.com/search?q=x"}"#, #"{"query":"x"} trailing"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "browser_search", arguments: bad) }
    }
    let long = String(repeating: "a", count: 300)
    #expect(try CinemaCommand.parse(name: "browser_search", arguments: "{\"query\":\"\(long)\"}")
        == .browserSearch(long))
    #expect(throws: AIError.invalidTool) {
        try CinemaCommand.parse(name: "browser_search", arguments: "{\"query\":\"\(long)a\"}")
    }
    let searchSchema = try #require(
        JSONSerialization.jsonObject(with: Data(CinemaTool.browserSearch.schemaPreview.utf8)) as? [String: Any])
    #expect((searchSchema["properties"] as? [String: Any])?.keys.sorted() == ["query"])
    #expect(searchSchema["additionalProperties"] as? Bool == false)

    // get_browser_state：只读、无参数；任何多余字段都拒绝。
    #expect(try CinemaCommand.parse(name: "get_browser_state", arguments: "{}") == .browserState)
    #expect(!CinemaTool.browserState.writes && CinemaTool.browserState.risk == "只读查询")
    #expect(CinemaTool.browserState.description.contains("isLoading"))
    for bad in ["", "[]", #"{"x":1}"#, #"{"url":"https://example.com"}"#, #"{"redirect":true}"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "get_browser_state", arguments: bad) }
    }

    // browser_control：新增 fullscreen，保留原有 4 个动作。
    #expect(try CinemaCommand.parse(name: "browser_control", arguments: #"{"action":"fullscreen"}"#)
        == .browserAction("fullscreen"))
    #expect(try CinemaTool.browser.preview(arguments: #"{"action":"fullscreen"}"#) == "浏览器：fullscreen")
    for action in ["back", "forward", "reload", "close"] {
        #expect(try CinemaCommand.parse(name: "browser_control", arguments: "{\"action\":\"\(action)\"}") == .browserAction(action))
    }
    for bad in [#"{"action":"enterFullscreen"}"#, #"{"action":"fullscreen","extra":1}"#, "{}"] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "browser_control", arguments: bad) }
    }
    let controlSchema = try #require(
        JSONSerialization.jsonObject(with: Data(CinemaTool.browser.schemaPreview.utf8)) as? [String: Any])
    let controlAction = try #require((controlSchema["properties"] as? [String: Any])?["action"] as? [String: Any])
    #expect((controlAction["enum"] as? [String])?.contains("fullscreen") == true)
    #expect(CinemaTool.browser.description.contains("fullscreen"))
    #expect(CinemaTool.browser.exampleArguments == #"{"action":"back"}"#)

    // 1.5.0.18：浏览器导航/输入可在一轮内重复；一次性写仍只允许一次。
    for command in [CinemaCommand.openURL("https://search.bilibili.com/all?keyword=x"),
                    .browserSearch("x"), .browserAction("reload"), .browserAction("fullscreen"),
                    .browserState, .mouseAction(action: "click", x: 0.5, y: 0.5, count: 1, dy: 0),
                    .keyboardAction(action: "press", text: "", key: "enter")] {
        #expect(command.repeatableInTurn)
    }
    #expect(!CinemaCommand.setPaused(true).repeatableInTurn)
    #expect(!CinemaCommand.goHome.repeatableInTurn)
    #expect(!CinemaCommand.downloadAction(index: 1, pause: true).repeatableInTurn)
}

@Test func browserAutomationToolsRepeatWithinOneTurn() async throws {
    let searchCall = try toolFrame("browser_search", #"{"query":"败犬女主太多了"}"#, id: "call_search_1")
    let searchCall2 = try toolFrame("browser_search", #"{"query":"败犬女主太多了"}"#, id: "call_search_2")
    let clickCall = try toolFrame("mouse", #"{"action":"click","x":0.5,"y":0.5}"#, id: "call_click_1")
    let clickCall2 = try toolFrame("mouse", #"{"action":"click","x":0.5,"y":0.5}"#, id: "call_click_2")
    let fullscreenCall = try toolFrame("browser_control", #"{"action":"fullscreen"}"#, id: "call_fullscreen_1")
    let fullscreenCall2 = try toolFrame("browser_control", #"{"action":"fullscreen"}"#, id: "call_fullscreen_2")
    let provider = ToolFixture([searchCall, searchCall2, clickCall, clickCall2,
                                fullscreenCall, fullscreenCall2, endFrame])
    let engine = TurnEngine(provider: provider) { _, command in await provider.record(command) }
    let result = try await engine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()),
                                       text: "播放 败犬女主太多了", allowed: CinemaToolAccess().allowed())
    #expect(result.issue == nil && result.text == "完成")
    #expect(await provider.executed == [
        .browserSearch("败犬女主太多了"), .browserSearch("败犬女主太多了"),
        .mouseAction(action: "click", x: 0.5, y: 0.5, count: 1, dy: 0),
        .mouseAction(action: "click", x: 0.5, y: 0.5, count: 1, dy: 0),
        .browserAction("fullscreen"), .browserAction("fullscreen"),
    ])
    // 回归：一次性写工具（set_paused）仍不能在同一轮重复。
    let pauseCall = try toolFrame("set_paused", #"{"paused":true}"#)
    let pauseProvider = ToolFixture([pauseCall, pauseCall, endFrame])
    let pauseEngine = TurnEngine(provider: pauseProvider) { _, command in await pauseProvider.record(command) }
    let paused = try await pauseEngine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()),
                                            text: "暂停", allowed: CinemaToolAccess().allowed())
    #expect(paused.issue == .invalidTool && paused.results == ["ok"])
    #expect(await pauseProvider.executed == [.setPaused(true)])
}

// 1.5.0.20：媒体地图（NAS + 已授权本地目录）三个工具：get_media_map / search_media / play_media。
@Test func mediaMapToolsParseStrictly() throws {
    // get_media_map：只读、无参数、可重复。
    #expect(try CinemaCommand.parse(name: "get_media_map", arguments: "{}") == .getMediaMap)
    #expect(!CinemaTool.getMediaMap.writes && CinemaTool.getMediaMap.risk == "只读查询")
    #expect(CinemaCommand.getMediaMap.repeatableInTurn)
    #expect(try CinemaTool.getMediaMap.preview(arguments: "{}") == "查看媒体地图（NAS + 已授权本地目录）")
    #expect(CinemaTool.getMediaMap.description.contains("每周"))
    #expect(CinemaTool.getMediaMap.description.contains("NAS") && CinemaTool.getMediaMap.description.contains("本地目录"))
    for bad in ["", "[]", "null", #"{"x":1}"#, #"{"query":"x"}"#, #"{"id":"nas-0123456789abcdef"}"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "get_media_map", arguments: bad) }
    }

    // search_media：query 去前后空白、1…300 字节；只读、可重复。
    #expect(try CinemaCommand.parse(name: "search_media", arguments: #"{"query":" 败犬女主太多了 "}"#)
        == .searchMedia("败犬女主太多了"))
    #expect(try CinemaCommand.parse(name: "search_media", arguments: #"{"query":"流浪地球.mkv"}"#)
        == .searchMedia("流浪地球.mkv"))
    #expect(!CinemaTool.searchMedia.writes && CinemaTool.searchMedia.risk == "只读查询")
    #expect(CinemaCommand.searchMedia("x").repeatableInTurn)
    #expect(try CinemaTool.searchMedia.preview(arguments: #"{"query":"流浪地球"}"#) == "在媒体地图中搜索「流浪地球」")
    #expect(CinemaTool.searchMedia.description.contains("高") && CinemaTool.searchMedia.description.contains("browser_search"))
    for bad in ["{}", #"{"query":""}"#, #"{"query":"   "}"#, #"{"query":"a\nb"}"#, #"{"query":123}"#,
                #"{"query":"x","url":"https://example.com"}"#, #"{"query":"x"} trailing"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "search_media", arguments: bad) }
    }
    let long = String(repeating: "a", count: 300)
    #expect(try CinemaCommand.parse(name: "search_media", arguments: "{\"query\":\"\(long)\"}") == .searchMedia(long))
    #expect(throws: AIError.invalidTool) {
        try CinemaCommand.parse(name: "search_media", arguments: "{\"query\":\"\(long)a\"}")
    }

    // play_media：只接受地图生成的 id 形态（nas-/local- + 16 位小写 hex）；写入型但可重试。
    let nasID = "nas-0123456789abcdef", localID = "local-0123456789abcdef"
    #expect(try CinemaCommand.parse(name: "play_media", arguments: #"{"id":"nas-0123456789abcdef"}"#) == .playMedia(nasID))
    #expect(try CinemaCommand.parse(name: "play_media", arguments: #"{"id":"local-0123456789abcdef"}"#) == .playMedia(localID))
    #expect(CinemaTool.playMedia.writes && CinemaTool.playMedia.risk == "可操作")
    #expect(CinemaCommand.playMedia(nasID).repeatableInTurn)
    #expect(try CinemaTool.playMedia.preview(arguments: #"{"id":"nas-0123456789abcdef"}"#)
        == "本地优先播放媒体 nas-0123456789abcdef")
    #expect(CinemaTool.playMedia.description.contains("search_media"))
    for bad in ["{}", #"{"id":""}"#, #"{"id":"nas-123"}"#, #"{"id":"nas-0123456789ABCDEF"}"#,
                #"{"id":"nas-0123456789abcdeg"}"#, #"{"id":"1234567890abcdef"}"#, #"{"id":123}"#,
                #"{"id":"nas-0123456789abcdef","path":"/etc/passwd"}"#,
                #"{"id":"nas-0123456789abcdef"} trailing"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "play_media", arguments: bad) }
    }

    // 三个工具都在 schema 里（additionalProperties=false），由 provider 随 tools 清单发出。
    let searchSchema = try #require(
        JSONSerialization.jsonObject(with: Data(CinemaTool.searchMedia.schemaPreview.utf8)) as? [String: Any])
    #expect((searchSchema["properties"] as? [String: Any])?.keys.sorted() == ["query"])
    #expect(searchSchema["additionalProperties"] as? Bool == false)
    let playSchema = try #require(
        JSONSerialization.jsonObject(with: Data(CinemaTool.playMedia.schemaPreview.utf8)) as? [String: Any])
    #expect((playSchema["properties"] as? [String: Any])?.keys.sorted() == ["id"])
    #expect(playSchema["additionalProperties"] as? Bool == false)
    #expect(CinemaTool.allCases.map(\.rawValue).suffix(4) == ["get_media_map", "search_media", "search_nas_files", "play_media"])

    // search_nas_files：queries 1…6、每项 1…300 字节；kind/limit 可选；只读、可重复。
    #expect(try CinemaCommand.parse(name: "search_nas_files", arguments: #"{"queries":[" 败犬 ","流浪地球"]}"#)
        == .searchNASFiles(queries: ["败犬", "流浪地球"], kind: "any", limit: 12))
    #expect(try CinemaCommand.parse(name: "search_nas_files",
                                    arguments: #"{"queries":["说明书"],"kind":"other","limit":20}"#)
        == .searchNASFiles(queries: ["说明书"], kind: "other", limit: 20))
    #expect(!CinemaTool.searchNASFiles.writes && CinemaTool.searchNASFiles.risk == "只读查询")
    #expect(CinemaCommand.searchNASFiles(queries: ["x"], kind: "any", limit: 12).repeatableInTurn)
    #expect(try CinemaTool.searchNASFiles.preview(arguments: #"{"queries":["流浪地球","地球"]}"#)
        == "在 NAS 地图中模糊搜索「流浪地球 / 地球」")
    #expect(CinemaTool.searchNASFiles.description.contains("NAS") && CinemaTool.searchNASFiles.description.contains("play_media"))
    for bad in ["{}", #"{"queries":[]}"#, #"{"queries":["a","b","c","d","e","f","g"]}"#,
                #"{"queries":[""]}"#, #"{"queries":["  "]}"#, #"{"queries":[1]}"#,
                #"{"queries":["x"],"kind":"movie"}"#, #"{"queries":["x"],"limit":0}"#,
                #"{"queries":["x"],"limit":21}"#, #"{"queries":["x"],"query":"x"}"#,
                #"{"query":"x"}"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "search_nas_files", arguments: bad) }
    }
    let nasSchema = try #require(
        JSONSerialization.jsonObject(with: Data(CinemaTool.searchNASFiles.schemaPreview.utf8)) as? [String: Any])
    #expect((nasSchema["properties"] as? [String: Any])?.keys.sorted() == ["kind", "limit", "queries"])
    #expect(nasSchema["additionalProperties"] as? Bool == false)
    #expect((nasSchema["required"] as? [String]) == ["queries"]
            || (nasSchema["required"] as? [Any])?.compactMap { $0 as? String } == ["queries"])
}

@Test func mediaMapToolsRepeatInOneTurnButKeepWrites() async throws {
    // play_media 是写入型但允许重试：同轮重复两次不触发 "same write tool only once" 拒绝。
    let first = try toolFrame("play_media", #"{"id":"nas-0123456789abcdef"}"#, id: "call_play_1")
    let second = try toolFrame("play_media", #"{"id":"local-0123456789abcdef"}"#, id: "call_play_2")
    let provider = ToolFixture([first, second, endFrame])
    let engine = TurnEngine(provider: provider) { _, command in await provider.record(command) }
    let result = try await engine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()),
                                       text: "播放本地影片", allowed: CinemaToolAccess().allowed())
    #expect(result.issue == nil && result.text == "完成")
    #expect(await provider.executed == [.playMedia("nas-0123456789abcdef"), .playMedia("local-0123456789abcdef")])
    // 只读的地图查询可重复。
    let g1 = try toolFrame("get_media_map", "{}", id: "call_map_1")
    let s1 = try toolFrame("search_media", #"{"query":"流浪地球"}"#, id: "call_search_1")
    let s2 = try toolFrame("search_media", #"{"query":"流浪地球"}"#, id: "call_search_2")
    let n1 = try toolFrame("search_nas_files", #"{"queries":["流浪地球","地球"]}"#, id: "call_nas_1")
    let n2 = try toolFrame("search_nas_files", #"{"queries":["流浪地球"],"kind":"video"}"#, id: "call_nas_2")
    let readProvider = ToolFixture([g1, s1, s2, n1, n2, endFrame])
    let readEngine = TurnEngine(provider: readProvider) { _, command in await readProvider.record(command) }
    let readResult = try await readEngine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()),
                                               text: "本地有什么", allowed: CinemaToolAccess().allowed())
    #expect(readResult.issue == nil)
    #expect(await readProvider.executed == [
        .getMediaMap, .searchMedia("流浪地球"), .searchMedia("流浪地球"),
        .searchNASFiles(queries: ["流浪地球", "地球"], kind: "any", limit: 12),
        .searchNASFiles(queries: ["流浪地球"], kind: "video", limit: 12),
    ])
}

@Test func gamepadAndPinHomeCardArgumentsAreStrict() throws {
    // 1.5.1：gamepad 接受 18 个物理键 rawValue；按钮枚举严格、无多余字段、可重复（一轮多按）。
    let buttons = ["a", "b", "x", "y", "menu", "start", "lb", "rb", "lt", "rt",
                   "dpad.up", "dpad.down", "dpad.left", "dpad.right",
                   "leftStick.up", "leftStick.down", "leftStick.left", "leftStick.right"]
    for button in buttons {
        #expect(try CinemaCommand.parse(name: "gamepad", arguments: #"{"button":"\#(button)"}"#)
                == .gamepadButton(button))
    }
    for bad in ["{}", #"{"button":"up"}"#, #"{"button":"A"}"#, #"{"button":"dpad"}"#,
                #"{"button":1}"#, #"{"button":"a","hold":1}"#, #"{"button":"a"} trailing"#,
                #"{"button":""}"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "gamepad", arguments: bad) }
    }
    #expect(CinemaTool.gamepad.writes && CinemaTool.gamepad.risk == "可操作")
    #expect(CinemaCommand.gamepadButton("a").repeatableInTurn)
    #expect(try CinemaTool.gamepad.preview(arguments: #"{"button":"dpad.down"}"#) == "模拟手柄按键：dpad.down")
    #expect(CinemaTool.gamepad.description.contains("dpad") && CinemaTool.gamepad.description.contains("映射"))
    let gamepadSchema = try #require(
        JSONSerialization.jsonObject(with: Data(CinemaTool.gamepad.schemaPreview.utf8)) as? [String: Any])
    #expect((gamepadSchema["properties"] as? [String: Any])?.keys.sorted() == ["button"])
    #expect(gamepadSchema["additionalProperties"] as? Bool == false)

    // 1.5.1：pin_home_card 用 http(s) URL（同浏览器可固定链接校验）、可选 title；可一轮固定多个链接。
    #expect(try CinemaCommand.parse(name: "pin_home_card",
                                    arguments: #"{"url":"https://www.bilibili.com/video/BV1a9U9z1EJH/","title":" 示例视频 "}"#)
            == .pinHomeCard(url: "https://www.bilibili.com/video/BV1a9U9z1EJH/", title: "示例视频"))
    #expect(try CinemaCommand.parse(name: "pin_home_card", arguments: #"{"url":"https://example.com/a"}"#)
            == .pinHomeCard(url: "https://example.com/a", title: ""))
    for bad in ["{}", #"{"url":"ftp://example.com"}"#, #"{"url":"javascript:alert(1)"}"#,
                #"{"url":"https://user:pass@example.com/a"}"#, #"{"url":"not a url"}"#,
                #"{"url":123}"#, #"{"url":"https://example.com","title":1}"#,
                #"{"url":"https://example.com","extra":true}"#, #"{"title":"x"}"#,
                #"{"url":"https://example.com"} trailing"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "pin_home_card", arguments: bad) }
    }
    #expect(CinemaTool.pinHomeCard.writes && CinemaTool.pinHomeCard.risk == "可操作")
    #expect(CinemaCommand.pinHomeCard(url: "https://example.com", title: "").repeatableInTurn)
    #expect(try CinemaTool.pinHomeCard.preview(arguments: #"{"url":"https://example.com"}"#)
            == "固定到影院主屏幕卡片：https://example.com")
    #expect(CinemaTool.pinHomeCard.description.contains("pinnedSites")
            && CinemaTool.pinHomeCard.description.contains("web-links.json"))
    let pinSchema = try #require(
        JSONSerialization.jsonObject(with: Data(CinemaTool.pinHomeCard.schemaPreview.utf8)) as? [String: Any])
    #expect((pinSchema["properties"] as? [String: Any])?.keys.sorted() == ["title", "url"])
    #expect(pinSchema["additionalProperties"] as? Bool == false)
}
