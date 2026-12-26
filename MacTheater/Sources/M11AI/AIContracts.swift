// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum AIError: Error, LocalizedError, Equatable, Sendable {
    case configuration, unauthorized, rateLimited, badResponse, incomplete, invalidTool, limit, unavailable, timedOut, busy, conflict, denied
    case resultExpired, sessionFull
    /// HTTP 404/405: the resolved API path does not exist or does not accept POST.
    case endpointNotFound
    /// Any other HTTP 4xx rejection (bad model name, unsupported payload, …).
    case requestRejected
    /// HTTP 3xx: redirects are never followed automatically; enter the final HTTPS URL.
    case redirected
    /// Transport failure before an HTTP response (DNS, TLS, offline, …).
    case network
    public var errorDescription: String? {
        switch self {
        case .configuration: "请检查 HTTPS 服务地址、模型和密钥；地址可填 API 根地址，也可填完整的 .../chat/completions（Claude 为 .../v1/messages）地址。"
        case .unauthorized: "服务拒绝认证，请在本机检查密钥和权限。"
        case .rateLimited: "模型服务请求过多，请稍后重试。"
        case .badResponse: "模型回复格式不符合协议；请确认地址是模型 API 地址且协议选择正确。"
        case .incomplete: "模型回复不完整，本轮提案未执行。"
        case .invalidTool: "不支持的操作或参数。"
        case .limit: "已达到本轮上限。"
        case .unavailable: "模型服务暂时不可用，请稍后重试。"
        case .timedOut: "本轮请求超时。"
        case .busy: "请等待当前任务完成，或先取消。"
        case .conflict: "请求已变化，请重新发送。"
        case .denied: "当前设备或会话没有此操作权限。"
        case .resultExpired: "该请求此前已完成，结果已超出保留窗口，未重新执行；请重新发送。"
        case .sessionFull: "会话记录已满；未重新执行，请重新开始会话后再试。"
        case .endpointNotFound:
            "接口地址不存在（HTTP 404）或方法不被接受（HTTP 405）。请检查协议和地址：可填 API 根地址（如 https://api.deepseek.com 或 .../v1），也可填完整的 .../chat/completions 地址；Claude 为 .../v1/messages。"
        case .requestRejected: "模型服务拒绝了请求（HTTP 4xx）。请检查模型名称、请求大小和接口地址。"
        case .redirected: "模型服务返回了重定向（HTTP 3xx），未自动跟随。请直接填写最终的 HTTPS 地址。"
        case .network: "无法连接到模型服务：请检查网络连接和 HTTPS 地址后重试。"
        }
    }
}

public enum AIProtocol: String, CaseIterable, Sendable {
    case openAI = "OpenAI Compatible", gemini = "Gemini", claude = "Claude"
}

public struct AIEndpoint: Hashable, Sendable {
    public let url: URL
    public let model: String
    public let kind: AIProtocol
    public init(url: URL, model: String, kind: AIProtocol = .openAI) throws {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !model.isEmpty, model.utf8.count <= 200, model.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AIError.configuration
        }
        if kind == .gemini, model.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) == nil { throw AIError.configuration }
        self.url = url; self.model = model; self.kind = kind
    }

    /// The URL a provider request is actually sent to.
    ///
    /// `url` stays exactly as configured by the user (and is the API-key account binding in
    /// `AIVault`), so it is never rewritten. This computed property resolves the protocol-
    /// specific endpoint from either an API root or a full endpoint address:
    /// - OpenAI Compatible: `…`, `…/`, `…/v1`, `…/v1/` append `chat/completions`; a URL
    ///   already ending in `/chat/completions` is used as-is. Other path prefixes keep
    ///   their prefix (e.g. `…/v1beta/openai` → `…/v1beta/openai/chat/completions`).
    /// - Claude: `…`, `…/`, `…/v1`, `…/v1/` resolve to `/v1/messages`; a URL already ending
    ///   in `/messages` is used as-is; a path ending in `/v1` gets `/messages`, otherwise
    ///   `/v1/messages` is appended.
    /// - Gemini: unchanged — `url/models/<model>:streamGenerateContent?alt=sse`.
    public var requestURL: URL {
        switch kind {
        case .openAI:
            let path = Self.trimmedPath(url)
            let resolved: String
            if path.isEmpty { resolved = "/chat/completions" }
            else if path == "/v1" { resolved = "/v1/chat/completions" }
            else if path.hasSuffix("/chat/completions") { resolved = path }
            else { resolved = path + "/chat/completions" }
            return Self.replacingPath(of: url, with: resolved)
        case .claude:
            let path = Self.trimmedPath(url)
            let resolved: String
            if path.isEmpty || path == "/v1" { resolved = "/v1/messages" }
            else if path.hasSuffix("/messages") { resolved = path }
            else if path.hasSuffix("/v1") { resolved = path + "/messages" }
            else { resolved = path + "/v1/messages" }
            return Self.replacingPath(of: url, with: resolved)
        case .gemini:
            let endpoint = url.appendingPathComponent("models").appendingPathComponent(model + ":streamGenerateContent")
            return endpoint.appending(queryItems: [URLQueryItem(name: "alt", value: "sse")])
        }
    }

    private static func trimmedPath(_ url: URL) -> String {
        var path = url.path(percentEncoded: true)
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func replacingPath(of url: URL, with path: String) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.percentEncodedPath = path
        return components.url ?? url
    }
}

public enum CinemaTool: String, CaseIterable, Sendable {
    case appState = "get_app_state", playback = "get_playback_state", downloads = "list_downloads"
    case pause = "set_paused", seekPlayback = "seek_playback", downloadAction = "download_action", addDownload = "add_download"
    case openURL = "open_url", browserSearch = "browser_search", browserState = "get_browser_state"
    case browser = "browser_control", goHome = "go_home"
    case audio = "audio"
    case workspace = "workspace", memory = "memory"
    case webFetch = "web_fetch", runCommand = "run_command"
    case mouse = "mouse", keyboard = "keyboard", screenshot = "screenshot"
    case contextUsage = "context_usage", compressContext = "compress_context"
    case scheduleWakeup = "schedule_wakeup"
    case gamepad = "gamepad", pinHomeCard = "pin_home_card"
    case getMediaMap = "get_media_map", searchMedia = "search_media", searchNASFiles = "search_nas_files", playMedia = "play_media"

    /// 1.5.0 全授权：默认全部工具开放（由用户在「工具权限与参数预演」逐个停用）。
    public var writes: Bool {
        ![.appState, .playback, .downloads, .contextUsage, .browserState, .getMediaMap, .searchMedia, .searchNASFiles].contains(self)
    }
    public var risk: String { writes ? "可操作" : "只读查询" }
    public var localOnly: Bool { false }
    /// Starting arguments for the local "仅校验，不执行" preview UI. Never executed automatically.
    public var exampleArguments: String {
        switch self {
        case .pause: #"{"paused":true}"#
        case .seekPlayback: #"{"deltaSeconds":10}"#
        case .downloadAction: #"{"index":1,"pause":true}"#
        case .addDownload: #"{"magnet":"magnet:?xt=urn:btih:EXAMPLE"}"#
        case .openURL: #"{"url":"https://example.com"}"#
        case .browserSearch: #"{"query":"败犬女主太多了"}"#
        case .browserState: "{}"
        case .browser: #"{"action":"back"}"#
        case .audio: #"{"action":"up"}"#
        case .workspace: #"{"action":"list"}"#
        case .memory: #"{"action":"write","key":"note","text":"示例便条"}"#
        case .webFetch: #"{"url":"https://example.com"}"#
        case .runCommand: #"{"command":"sw_vers"}"#
        case .mouse: #"{"action":"move","x":0.5,"y":0.5}"#
        case .keyboard: #"{"action":"press","key":"enter"}"#
        case .contextUsage: "{}"
        case .compressContext: "{}"
        case .scheduleWakeup: #"{"kind":"timer","seconds":60,"prompt":"检查当前下载进度并汇报。","label":"下载检查"}"#
        case .gamepad: #"{"button":"a"}"#
        case .pinHomeCard: #"{"url":"https://www.bilibili.com/video/BV1a9U9z1EJH/","title":"示例视频"}"#
        case .getMediaMap: "{}"
        case .searchMedia: #"{"query":"败犬女主太多了"}"#
        case .searchNASFiles: #"{"queries":["败犬女主太多了","败犬"]}"#
        case .playMedia: #"{"id":"nas-0123456789abcdef"}"#
        default: "{}"
        }
    }
    public var schemaPreview: String {
        guard let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    public func preview(arguments: String) throws -> String {
        let proposal = try CinemaCommand.parse(name: rawValue, arguments: arguments)
        switch proposal {
        case .setPaused(let paused): return paused ? "暂停当前影片" : "继续当前影片"
        case .seekPlayback(let delta): return delta > 0
            ? "将当前影片进度前进 \(delta) 秒" : "将当前影片进度后退 \(-delta) 秒"
        case .downloadAction(let index, let pause): return pause
            ? "暂停下载列表第 \(index) 项" : "继续下载列表第 \(index) 项"
        case .addDownload(let magnet): return "用磁力链接发起 BT 下载（\(magnet.prefix(60))…）"
        case .openURL(let url): return "在内置浏览器打开 \(url)"
        case .browserSearch(let query): return "在 B 站搜索「\(query)」"
        case .browserState: return "查看浏览器页面状态"
        case .browserAction(let action): return "浏览器：\(action)"
        case .goHome: return "返回影院首页"
        case .audioAction(let action): return "系统声音：\(action)"
        case .workspaceAction(let action, let path, let text):
            return action == "write" ? "写入工作区 \(path)（\(text.utf8.count) 字节）" : "工作区 \(action)：\(path)"
        case .memoryAction(let action, let key, let text):
            return action == "write" ? "写入记忆便条 \(key)（\(text.utf8.count) 字节）" : "记忆 \(action)：\(key)"
        case .webFetch(let url): return "联网抓取 \(url)"
        case .runCommand(let command): return "执行命令：\(command.prefix(120))"
        case .mouseAction(let action, let x, let y, let count, let dy):
            return action == "scroll" ? "鼠标滚动 dy=\(dy)" : "鼠标 \(action) (\(x), \(y))\(action == "click" ? " ×\(count)" : "")"
        case .keyboardAction(let action, let text, let key):
            return action == "type" ? "输入文字（\(text.count) 字）" : "按键：\(key)"
        case .screenshot: return "截屏并上传给模型"
        case .contextUsage: return "查看当前上下文用量"
        case .compressContext: return "压缩当前上下文"
        case .gamepadButton(let button): return "模拟手柄按键：\(button)"
        case .pinHomeCard(let url, _): return "固定到影院主屏幕卡片：\(url)"
        case .scheduleWakeup(let kind, let seconds, let event, let prompt, let label):
            switch kind {
            case "timer": return "\(seconds) 秒后唤醒 AI：\(prompt.prefix(60))"
            case "self_prompt": return "\(seconds == 0 ? "本轮结束后" : "\(seconds) 秒后")向 AI 发送预设指令：\(prompt.prefix(60))"
            default: return "事件唤醒（\(event)）：\(label.isEmpty ? String(prompt.prefix(60)) : label)"
            }
        case .getMediaMap: return "查看媒体地图（NAS + 已授权本地目录）"
        case .searchMedia(let query): return "在媒体地图中搜索「\(query.prefix(60))」"
        case .searchNASFiles(let queries, _, _): return "在 NAS 地图中模糊搜索「\(queries.joined(separator: " / ").prefix(60))」"
        case .playMedia(let id): return "本地优先播放媒体 \(id)"
        case .writeText(let text): return "写入指定文本，\(text.utf8.count) 字节"
        default: return description
        }
    }
    public var description: String {
        switch self {
        case .appState: "查询软件当前页面、窗口是否可见、是否可输入、键盘是否打开、媒体清理状态。开始操作前先看状态。"
        case .playback: "查询当前播放器阶段、播放进度/总时长、音量百分比与是否静音。"
        case .downloads: "列出下载任务（最多 20 项：匿名序号 1…N、状态、进度%）。序号用于 download_action；不含文件名/路径。"
        case .pause: "暂停（paused=true）或继续（paused=false）当前文件播放器。"
        case .seekPlayback: "当前影片进度前进或后退 deltaSeconds 秒（-60…60 的非零整数）。同一片才生效，由本机回读确认。"
        case .downloadAction: "按 list_downloads 的匿名序号（1…20）暂停（pause=true）或继续（pause=false）下载任务。"
        case .addDownload: "用 magnet 磁力链接发起新的 BT 下载（magnet 字段，如 magnet:?xt=urn:btih:…）。"
        case .openURL: "在影院内置浏览器打开一个 http/https 网址（url 字段，完整 URL）。"
        case .browserSearch: "只用内置浏览器搜索 B 站：把 query 当关键词打开 https://search.bilibili.com/all?keyword=…（自动百分号编码）。仅当本地媒体地图（NAS + 已授权本地目录）没有高置信度、用户明确要搜 B 站/网页，或用户说「搜索 X」想找网页结果时用；用户说「播放 X」必须先 search_media，本地没有高置信度才用它。不要用 Bing/其它搜索引擎、web_fetch、run_command 或外部浏览器代替。用户说「搜索 X」默认只看搜索结果并汇报（不必进视频页）；用户说「播放/看/找…视频」必须点开视频页并进入视频全屏才算完成。"
        case .browserState: "查询内置浏览器当前页面状态（只读白名单）：url、title、isLoading、canGoBack、videoFullscreen、是否 B 站视频页与未完成提示。加载中不要截图下结论；不返回页面正文。视频页未全屏时不能报告任务完成。"
        case .browser: "内置浏览器操作：action = back / forward / reload / close / fullscreen（fullscreen 进入或退出当前网页视频全屏；AI 调用会先激活窗口并回读）。"
        case .goHome: "返回影院首页。"
        case .audio: "系统声音：action = up（调大一步）/ down（调小一步）/ mute（静音）/ unmute（取消静音）。"
        case .workspace: "本地工作区内文件操作。action = list（列出文件）/ read（读文本，需 path）/ write（写文本，需 path 和 text；覆盖并保留旧版本）/ mkdir（新建目录，需 path）/ delete（删除文件或目录，需 path；不可恢复）。path 是相对工作区根的路径。需要先在 AI 页选择工作区根目录；配额超限会拒绝。"
        case .memory: "跨会话的本地记忆便条。action = list / read（需 key）/ write（需 key 和 text，覆盖）/ delete（需 key）。"
        case .webFetch: "联网抓取一个 http/https 网页，返回标题与正文文本（过长会截断）。不能访问本机文件或内网地址。"
        case .runCommand: "在本机用 /bin/zsh -lc 执行一条 shell 命令，返回退出码、标准输出和标准错误（超时/输出会截断）。拥有当前用户权限，请谨慎。不得用它启动、激活、退出或查询 MacTheater 自身（会被拒绝）。"
        case .mouse: "鼠标控制（屏幕相对坐标 x、y 均为 0…1，左上为 0,0）。action = move（x,y）/ click（x,y，可选 count=1 或 2，左键）/ scroll（dy，正数向上滚，-10000…10000）。"
        case .keyboard: "键盘控制。action = type（text：输入文字）/ press（key：enter、escape、tab、space、delete、backspace、up、down、left、right、home、end、pageup、pagedown）。"
        case .screenshot: "截取影院窗口所在显示屏并作为图片附件随下一轮模型请求发送（不是另一块屏幕）。需要屏幕录制权限；失败时返回原因。"
        case .contextUsage: "查看当前这一轮已累积的上下文占用（模型上报的 total_tokens 与消息数、上限）。接近上限或每次长任务开始前可先查看。"
        case .compressContext: "压缩当前上下文：把较早的对话和工具结果总结成摘要，保留任务目标并继续。上下文较长或接近上限时调用；压缩由本机模型完成，不丢当前任务。"
        case .gamepad: "模拟手柄按键（按下→松开一次），走当前 M09 手柄映射和真实手柄同一输入通道；不影响鼠标键盘控制。button 取 a / b / x / y / menu / start / lb / rb / lt / rt / dpad.up / dpad.down / dpad.left / dpad.right / leftStick.up / leftStick.down / leftStick.left / leftStick.right。默认 A=确认、B=返回、X=字幕、Y=音轨、Start=播放/暂停、Menu=菜单、方向/左摇杆=移动、LB/RB=系统音量、LT/RT=翻页/映射动作；以当前手柄映射为准。用户要求“模拟手柄/用手柄按…”或需要原生手柄语义时用；普通点按、文字输入仍用 mouse/keyboard。"
        case .pinHomeCard: "把指定网页固定到影院主屏幕卡片（首页固定网站），复用浏览器现有的『固定到首页』存储与校验（同一份 pinnedSites、同 URL 去重、持久化）：url 必填 http/https 完整网址；title 可选（缺省用当前页面标题或域名）。已固定相同 URL 则更新标题，不重复；新卡片会出现在影院主屏幕卡片中。不要用 workspace/run_command 改 web-links.json。"
        case .scheduleWakeup: "给自己设置未来自动唤醒。kind=timer：seconds（1…86400）秒后把 prompt 作为新的用户指令发给自己；kind=self_prompt：seconds 为延迟（0=本轮结束后，最大 86400）；kind=event：event 可为 playback_ended（当前/接下来的播放结束后）或 downloads_finished（设置时正在进行的下载全部不再进行）。label 可选，用于显示。可多次设置；触发时本机自动运行一轮 AI。"
        case .getMediaMap: "查看本地媒体地图（NAS + 已授权本地目录，只读）：是否已生成、生成时间/是否超过 7 天、总数与视频数、是否截断、视频文件名摘要和用法。首次授权自动生成，此后每周自动更新。"
        case .searchMedia: "在本地媒体地图里按文件名搜索（只读）：自动去扩展名/标点/常见命令前缀并按精确、包含、目录、模糊相似度评分，返回 top ≤5，含 id、名称、位置、类型与高/中/低置信度。用户说「播放 X/放 X/看 X」时先调它；只有「高」置信度才可 play_media，中/低置信度不要硬当命中。无高置信度时结果会提示去 browser_search。"
        case .searchNASFiles: "在已授权 NAS 的文件名地图里模糊搜索（只读）：一次可给 1–6 个候选词，按精确/包含/目录/模糊相似度打分，同一文件取最高分后合并去重，返回一组候选（默认 12，最多 20），含 id、名称、类型、位置、命中原因、对应候选词与置信度。只搜 NAS，不搜本地目录，不搜文件内容。从结果里挑选；视频/音频才 play_media，其他文件只汇报位置。NAS 条目为 0 或地图截断时，不要把没搜到说成盘上没有。"
        case .playMedia: "播放媒体地图里已有的视频/音频（NAS 或已授权本地目录）：从地图按 id 取条目并启动真实文件页播放，随后回读播放器；仅允许仍授权/仍连接的文件，stale 会报错且不会自动扩权。只能使用 search_media / search_nas_files 返回的 id 或地图里已有的 id；可重试。"
        }
    }
    var schema: [String: Any] {
        func obj(_ properties: [String: Any], _ required: [String]) -> [String: Any] {
            ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
        }
        let str: (String) -> [String: Any] = { desc in ["type": "string", "description": desc] }
        let action: ([String]) -> [String: Any] = { ["type": "string", "enum": $0] }
        switch self {
        case .pause: return obj(["paused": ["type": "boolean"]], ["paused"])
        case .seekPlayback: return obj(["deltaSeconds": ["type": "integer", "minimum": -60, "maximum": 60,
                                                       "description": "非零整数；正数前进、负数后退"]], ["deltaSeconds"])
        case .downloadAction: return obj(["index": ["type": "integer", "minimum": 1, "maximum": 20],
                                           "pause": ["type": "boolean"]], ["index", "pause"])
        case .addDownload: return obj(["magnet": str("磁力链接（magnet:?…）")], ["magnet"])
        case .openURL: return obj(["url": str("http/https 完整网址")], ["url"])
        case .browserSearch: return obj(["query": str("B 站搜索关键词（1–100 字；不要填网址）")], ["query"])
        case .browserState: return obj([:], [])
        case .browser: return obj(["action": action(["back", "forward", "reload", "close", "fullscreen"])], ["action"])
        case .audio: return obj(["action": action(["up", "down", "mute", "unmute"])], ["action"])
        case .workspace: return obj(["action": action(["list", "read", "write", "mkdir", "delete"]),
                                     "path": str("相对工作区根的路径（write/mkdir/read/delete 必填）"),
                                     "text": str("要写入的文本（write 必填）")], ["action"])
        case .memory: return obj(["action": action(["list", "read", "write", "delete"]),
                                  "key": str("便条名（read/write/delete 必填，≤100 字节）"),
                                  "text": str("便条内容（write 必填）")], ["action"])
        case .webFetch: return obj(["url": str("http/https 完整网址")], ["url"])
        case .runCommand: return obj(["command": str("要执行的 shell 命令")], ["command"])
        case .mouse: return obj(["action": action(["move", "click", "scroll"]),
                                 "x": ["type": "number", "minimum": 0, "maximum": 1],
                                 "y": ["type": "number", "minimum": 0, "maximum": 1],
                                 "count": ["type": "integer", "minimum": 1, "maximum": 2],
                                 "dy": ["type": "number", "minimum": -10000, "maximum": 10000]], ["action"])
        case .keyboard: return obj(["action": action(["type", "press"]),
                                    "text": str("type 时要输入的文字"),
                                    "key": action(["enter", "escape", "tab", "space", "delete", "backspace", "up", "down", "left", "right", "home", "end", "pageup", "pagedown"])], ["action"])
        case .screenshot: return obj([:], [])
        case .gamepad: return obj(["button": action(["a", "b", "x", "y", "menu", "start", "lb", "rb", "lt", "rt",
                                                    "dpad.up", "dpad.down", "dpad.left", "dpad.right",
                                                    "leftStick.up", "leftStick.down", "leftStick.left", "leftStick.right"])],
                                 ["button"])
        case .pinHomeCard: return obj(["url": str("http/https 完整网址"),
                                       "title": str("可选：主屏幕卡片标题（≤200 字）")], ["url"])
        case .contextUsage, .compressContext: return obj([:], [])
        case .scheduleWakeup: return obj([
            "kind": action(["timer", "self_prompt", "event"]),
            "seconds": ["type": "integer", "minimum": 0, "maximum": 86400,
                        "description": "timer 必填 1…86400；self_prompt 可选延迟（0=本轮结束后）；event 不要传"],
            "event": action(["playback_ended", "downloads_finished"]),
            "prompt": str("触发时发给 AI 的预设指令（必填，≤2000 字节）"),
            "label": str("可选显示名（≤60 字符）"),
        ], ["kind", "prompt"])
        case .getMediaMap: return obj([:], [])
        case .searchMedia: return obj(["query": str("媒体名称/关键词（1–300 字节；不要填网址）")], ["query"])
        case .searchNASFiles: return obj([
            "queries": ["type": "array", "minItems": 1, "maxItems": 6,
                        "items": str("候选词（1–300 字节；片名、别名、季集或文件夹名）"),
                        "description": "1 到 6 个候选词，本机分别模糊打分后合并去重"],
            "kind": action(["any", "video", "audio", "image", "subtitle", "other"]),
            "limit": ["type": "integer", "minimum": 1, "maximum": 20, "description": "返回条数，默认 12，上限 20"],
        ], ["queries"])
        case .playMedia: return obj(["id": str("search_media / search_nas_files 或 get_media_map 返回的媒体 id（nas-… / local-…）")], ["id"])
        default: return obj([:], [])
        }
    }
}

public enum CinemaCommand: Equatable, Sendable {
    case appState, playback, downloads
    case setPaused(Bool), seekPlayback(Int), downloadAction(index: Int, pause: Bool), addDownload(magnet: String)
    case openURL(String), browserSearch(String), browserState, browserAction(String), goHome, audioAction(String)
    case workspaceAction(action: String, path: String, text: String)
    case memoryAction(action: String, key: String, text: String)
    case webFetch(String), runCommand(String)
    case mouseAction(action: String, x: Double, y: Double, count: Int, dy: Double)
    case keyboardAction(action: String, text: String, key: String)
    case screenshot
    case contextUsage, compressContext
    /// kind: "timer" | "self_prompt" | "event"; seconds is the timer/delay (0 for event),
    /// event is "" unless kind == "event" ("playback_ended" | "downloads_finished").
    case scheduleWakeup(kind: String, seconds: Int, event: String, prompt: String, label: String)
    case gamepadButton(String), pinHomeCard(url: String, title: String)
    case getMediaMap, searchMedia(String), searchNASFiles(queries: [String], kind: String, limit: Int), playMedia(String)
    // Retained source-level cases for older call sites/tests; no longer exposed as tools.
    case openSite
    case readText, writeText(String), createFolder

    public var tool: CinemaTool {
        switch self {
        case .appState: .appState
        case .playback: .playback
        case .downloads: .downloads
        case .setPaused: .pause
        case .seekPlayback: .seekPlayback
        case .downloadAction: .downloadAction
        case .addDownload: .addDownload
        case .openURL: .openURL
        case .browserSearch: .browserSearch
        case .browserState: .browserState
        case .browserAction: .browser
        case .goHome: .goHome
        case .audioAction: .audio
        case .workspaceAction: .workspace
        case .memoryAction: .memory
        case .webFetch: .webFetch
        case .runCommand: .runCommand
        case .mouseAction: .mouse
        case .keyboardAction: .keyboard
        case .screenshot: .screenshot
        case .contextUsage: .contextUsage
        case .compressContext: .compressContext
        case .scheduleWakeup: .scheduleWakeup
        case .gamepadButton: .gamepad
        case .pinHomeCard: .pinHomeCard
        case .getMediaMap: .getMediaMap
        case .searchMedia: .searchMedia
        case .searchNASFiles: .searchNASFiles
        case .playMedia: .playMedia
        case .openSite: .openURL
        case .readText, .writeText, .createFolder: .workspace
        }
    }

    /// These tools may legitimately repeat within one user turn without tripping the
    /// "same write tool only once" guard: observation, navigation/fetch, context management,
    /// scheduling and workspace/memory reads are idempotent or intentionally repeatable.
    public var repeatableInTurn: Bool {
        switch self {
        case .appState, .playback, .downloads, .screenshot, .webFetch, .browserState,
             .contextUsage, .compressContext, .scheduleWakeup,
             .gamepadButton, .pinHomeCard, .getMediaMap, .searchMedia, .searchNASFiles, .playMedia:
            return true
        // 1.5.0.18：浏览器导航与页面输入需要在一轮内多步完成（搜索→点击→等加载→全屏→重试），
        // 不是「一次性写」；重复调用无害或本就是重试路径。
        case .openURL, .browserSearch, .browserAction, .mouseAction, .keyboardAction:
            return true
        case .workspaceAction(let action, _, _), .memoryAction(let action, _, _):
            return action == "list" || action == "read"
        default:
            return false
        }
    }

    // Closed grammar: only the listed keys, exact JSON types (no NSNumber/Bool coercion),
    // bounded sizes. The model cannot smuggle extra parameters.
    static func parse(name: String, arguments: String) throws -> Self {
        guard let tool = CinemaTool(rawValue: name), arguments.utf8.count <= 120_000 else { throw AIError.invalidTool }
        let o = try object(arguments)
        switch tool {
        case .appState:
            try check(o); return .appState
        case .playback:
            try check(o); return .playback
        case .downloads:
            try check(o); return .downloads
        case .goHome:
            try check(o); return .goHome
        case .screenshot:
            try check(o); return .screenshot
        case .contextUsage:
            try check(o); return .contextUsage
        case .compressContext:
            try check(o); return .compressContext
        case .scheduleWakeup:
            try check(o, required: ["kind", "prompt"], optional: ["seconds", "event", "label"])
            guard let kind = string(o["kind"], maxBytes: 16), ["timer", "self_prompt", "event"].contains(kind),
                  let prompt = string(o["prompt"], maxBytes: 2000) else { throw AIError.invalidTool }
            let label = try stringOrNil(o["label"], maxBytes: 180) ?? ""
            switch kind {
            case "timer":
                guard o["event"] == nil, let seconds = integer(o["seconds"]), (1...86_400).contains(seconds) else {
                    throw AIError.invalidTool
                }
                return .scheduleWakeup(kind: kind, seconds: seconds, event: "", prompt: prompt, label: label)
            case "self_prompt":
                guard o["event"] == nil else { throw AIError.invalidTool }
                let seconds = o["seconds"] == nil ? 0 : integer(o["seconds"])
                guard let seconds, (0...86_400).contains(seconds) else { throw AIError.invalidTool }
                return .scheduleWakeup(kind: kind, seconds: seconds, event: "", prompt: prompt, label: label)
            default:
                guard o["seconds"] == nil,
                      let event = string(o["event"], maxBytes: 32),
                      ["playback_ended", "downloads_finished"].contains(event) else { throw AIError.invalidTool }
                return .scheduleWakeup(kind: kind, seconds: 0, event: event, prompt: prompt, label: label)
            }
        case .getMediaMap:
            try check(o); return .getMediaMap
        case .gamepad:
            try check(o, required: ["button"])
            guard let button = string(o["button"], maxBytes: 32),
                  ["a", "b", "x", "y", "menu", "start", "lb", "rb", "lt", "rt",
                   "dpad.up", "dpad.down", "dpad.left", "dpad.right",
                   "leftStick.up", "leftStick.down", "leftStick.left", "leftStick.right"].contains(button) else {
                throw AIError.invalidTool
            }
            return .gamepadButton(button)
        case .pinHomeCard:
            try check(o, required: ["url"], optional: ["title"])
            let url = try httpURL(o["url"])
            let rawTitle = try stringOrNil(o["title"], maxBytes: 800) ?? ""
            let title = String(rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            return .pinHomeCard(url: url, title: title)
        case .searchMedia:
            try check(o, required: ["query"])
            guard let raw = string(o["query"], maxBytes: 300) else { throw AIError.invalidTool }
            let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, query.utf8.count <= 300 else { throw AIError.invalidTool }
            return .searchMedia(query)
        case .searchNASFiles:
            try check(o, required: ["queries"], optional: ["kind", "limit"])
            guard let queries = stringArray(o["queries"], maxItems: 6, maxBytes: 300) else { throw AIError.invalidTool }
            let kind = try stringOrNil(o["kind"], maxBytes: 16) ?? "any"
            guard ["any", "video", "audio", "image", "subtitle", "other"].contains(kind) else { throw AIError.invalidTool }
            let limit = o["limit"] == nil ? 12 : integer(o["limit"])
            guard let limit, (1...20).contains(limit) else { throw AIError.invalidTool }
            return .searchNASFiles(queries: queries, kind: kind, limit: limit)
        case .playMedia:
            try check(o, required: ["id"])
            guard let id = string(o["id"], maxBytes: 40), validMediaID(id) else { throw AIError.invalidTool }
            return .playMedia(id)
        case .pause:
            try check(o, required: ["paused"])
            guard let paused = boolean(o["paused"]) else { throw AIError.invalidTool }
            return .setPaused(paused)
        case .seekPlayback:
            try check(o, required: ["deltaSeconds"])
            guard let delta = integer(o["deltaSeconds"]), delta != 0, (-60...60).contains(delta) else { throw AIError.invalidTool }
            return .seekPlayback(delta)
        case .downloadAction:
            try check(o, required: ["index", "pause"])
            guard let index = integer(o["index"]), (1...20).contains(index), let pause = boolean(o["pause"]) else { throw AIError.invalidTool }
            return .downloadAction(index: index, pause: pause)
        case .addDownload:
            try check(o, required: ["magnet"])
            guard let magnet = string(o["magnet"], maxBytes: 4096), magnet.hasPrefix("magnet:?"), magnet.utf8.count > 12 else { throw AIError.invalidTool }
            return .addDownload(magnet: magnet)
        case .openURL, .webFetch:
            try check(o, required: ["url"])
            let url = try httpURL(o["url"])
            return tool == .openURL ? .openURL(url) : .webFetch(url)
        case .browser:
            try check(o, required: ["action"])
            guard let a = string(o["action"], maxBytes: 16), ["back", "forward", "reload", "close", "fullscreen"].contains(a) else { throw AIError.invalidTool }
            return .browserAction(a)
        case .browserSearch:
            try check(o, required: ["query"])
            guard let raw = string(o["query"], maxBytes: 300) else { throw AIError.invalidTool }
            let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, query.utf8.count <= 300 else { throw AIError.invalidTool }
            return .browserSearch(query)
        case .browserState:
            try check(o); return .browserState
        case .audio:
            try check(o, required: ["action"])
            guard let a = string(o["action"], maxBytes: 16), ["up", "down", "mute", "unmute"].contains(a) else { throw AIError.invalidTool }
            return .audioAction(a)
        case .workspace:
            try check(o, required: ["action"], optional: ["path", "text"])
            guard let a = string(o["action"], maxBytes: 16), ["list", "read", "write", "mkdir", "delete"].contains(a) else { throw AIError.invalidTool }
            let path = try stringOrNil(o["path"], maxBytes: 1024) ?? ""
            let text = try stringOrNil(o["text"], maxBytes: 100_000) ?? ""
            if a == "list" {
                guard path.isEmpty, text.isEmpty else { throw AIError.invalidTool }
                return .workspaceAction(action: a, path: "", text: "")
            }
            if a == "write" {
                guard !path.isEmpty, o["text"] != nil else { throw AIError.invalidTool }
                return .workspaceAction(action: a, path: path, text: text)
            }
            guard !path.isEmpty, text.isEmpty else { throw AIError.invalidTool }
            return .workspaceAction(action: a, path: path, text: "")
        case .memory:
            try check(o, required: ["action"], optional: ["key", "text"])
            guard let a = string(o["action"], maxBytes: 16), ["list", "read", "write", "delete"].contains(a) else { throw AIError.invalidTool }
            let key = try stringOrNil(o["key"], maxBytes: 100) ?? ""
            let text = try stringOrNil(o["text"], maxBytes: 16_000) ?? ""
            if a == "list" {
                guard key.isEmpty, text.isEmpty else { throw AIError.invalidTool }
                return .memoryAction(action: a, key: "", text: "")
            }
            guard validKey(key) else { throw AIError.invalidTool }
            if a == "write" {
                guard o["text"] != nil else { throw AIError.invalidTool }
                return .memoryAction(action: a, key: key, text: text)
            }
            guard text.isEmpty else { throw AIError.invalidTool }
            return .memoryAction(action: a, key: key, text: "")
        case .runCommand:
            try check(o, required: ["command"])
            guard let command = string(o["command"], maxBytes: 4000), !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !command.contains("\0") else { throw AIError.invalidTool }
            return .runCommand(command)
        case .mouse:
            try check(o, required: ["action"], optional: ["x", "y", "count", "dy"])
            guard let a = string(o["action"], maxBytes: 16), ["move", "click", "scroll"].contains(a) else { throw AIError.invalidTool }
            if a == "scroll" {
                guard o["x"] == nil, o["y"] == nil, o["count"] == nil, let dy = number(o["dy"]), (-10_000...10_000).contains(dy) else { throw AIError.invalidTool }
                return .mouseAction(action: a, x: -1, y: -1, count: 1, dy: dy)
            }
            guard let x = number(o["x"]), let y = number(o["y"]), (0...1).contains(x), (0...1).contains(y), o["dy"] == nil else { throw AIError.invalidTool }
            if a == "move" { guard o["count"] == nil else { throw AIError.invalidTool }; return .mouseAction(action: a, x: x, y: y, count: 1, dy: 0) }
            let count = o["count"] == nil ? 1 : integer(o["count"])
            guard let count, (1...2).contains(count) else { throw AIError.invalidTool }
            return .mouseAction(action: a, x: x, y: y, count: count, dy: 0)
        case .keyboard:
            try check(o, required: ["action"], optional: ["text", "key"])
            guard let a = string(o["action"], maxBytes: 16), ["type", "press"].contains(a) else { throw AIError.invalidTool }
            if a == "type" {
                guard o["key"] == nil, let text = string(o["text"], maxBytes: 4000), !text.isEmpty, !text.contains("\0") else { throw AIError.invalidTool }
                return .keyboardAction(action: a, text: text, key: "")
            }
            let keys: Set<String> = ["enter", "escape", "tab", "space", "delete", "backspace", "up", "down", "left", "right", "home", "end", "pageup", "pagedown"]
            guard o["text"] == nil, let key = string(o["key"], maxBytes: 16), keys.contains(key) else { throw AIError.invalidTool }
            return .keyboardAction(action: a, text: "", key: key)
        }
    }

    private static func object(_ arguments: String) throws -> [String: Any] {
        guard arguments.utf8.count <= 120_000, let data = arguments.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data, options: []),
              let o = any as? [String: Any] else { throw AIError.invalidTool }
        return o
    }
    private static func check(_ o: [String: Any], required: Set<String> = [], optional: Set<String> = []) throws {
        let keys = Set(o.keys)
        guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else { throw AIError.invalidTool }
    }
    private static func string(_ value: Any?, maxBytes: Int) -> String? {
        guard let s = value as? String, !s.isEmpty, s.utf8.count <= maxBytes, s.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return s
    }
    private static func stringArray(_ value: Any?, maxItems: Int, maxBytes: Int) -> [String]? {
        guard let raw = value as? [Any], (1...maxItems).contains(raw.count) else { return nil }
        var out: [String] = []
        out.reserveCapacity(raw.count)
        for item in raw {
            guard let s = string(item, maxBytes: maxBytes) else { return nil }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else { return nil }
            out.append(trimmed)
        }
        return out
    }
    private static func stringOrNil(_ value: Any?, maxBytes: Int) throws -> String? {
        guard let value else { return nil }
        guard let s = value as? String, s.utf8.count <= maxBytes else { throw AIError.invalidTool }
        return s
    }
    private static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), abs(d) <= 1_000_000_000 else { return nil }
        return Int(d)
    }
    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
    private static func boolean(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    private static func httpURL(_ value: Any?) throws -> String {
        guard let s = string(value, maxBytes: 2048), let url = URL(string: s),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { throw AIError.invalidTool }
        return s
    }
    private static func validKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.utf8.count <= 100, key != ".", key != ".." else { return false }
        return key.rangeOfCharacter(from: .controlCharacters) == nil && !key.hasPrefix(" ") && !key.hasSuffix(" ")
    }
    /// 地图 id：`nas-` / `local-` + 16 位小写 hex（MediaMap.entryID）。只接受地图生成的形态。
    private static func validMediaID(_ id: String) -> Bool {
        let prefix: String
        if id.hasPrefix("nas-") { prefix = "nas-" }
        else if id.hasPrefix("local-") { prefix = "local-" }
        else { return false }
        let suffix = id.dropFirst(prefix.count)
        return suffix.count == 16 && suffix.allSatisfy { ($0.isNumber && $0.isASCII) || ("a"..."f").contains($0) }
    }
}

/// 1.5.0 全授权：默认把全部工具提供给模型（本机与已授权手机相同）；用户可在
/// 「工具权限与参数预演」里逐个停用。`isTest`（测试连接）永远不带工具。
public struct CinemaToolAccess: Sendable {
    public var isTest: Bool
    public var disabled: Set<CinemaTool>

    public init(isTest: Bool = false, disabled: Set<CinemaTool> = []) {
        self.isTest = isTest; self.disabled = disabled
    }

    public func allowed() -> Set<CinemaTool> {
        guard !isTest else { return [] }
        return Set(CinemaTool.allCases).subtracting(disabled)
    }
}

public struct ModelCall: Equatable, Sendable {
    public let id: String
    public let command: CinemaCommand
    let arguments: String
    var geminiID: String? = nil
}

public struct ModelReply: Sendable {
    public let text: String
    public let calls: [ModelCall]
    public let tokens: Int?
    // Opaque provider-only tool context; never sent to UI, audit or another provider.
    var geminiParts: Data? = nil
}

/// 1.5.0 多模态：随消息附带的图片（截图等）。只由本机/本轮工具产生或用户主动附加；
/// 不写盘、不写审计。Provider 负责按各自协议编码（OpenAI image_url / Claude image / Gemini inlineData）。
public struct AIImage: Sendable, Equatable {
    public let data: Data
    public let mimeType: String
    public init(data: Data, mimeType: String) { self.data = data; self.mimeType = mimeType }
}

public enum AIMessage: Sendable {
    case user(String), assistant(ModelReply), result(id: String, value: String)
    /// 图片附件消息：紧跟在产生它的工具结果（或用户输入）之后发给支持视觉的模型。
    case image(AIImage)
}

public protocol AIProvider: Sendable {
    func respond(messages: [AIMessage], allowed: Set<CinemaTool>,
                 delta: @escaping @Sendable (String) async -> Void) async throws -> ModelReply
}
