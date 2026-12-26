// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import CryptoKit
import M11AI
import M13Shell
import M14Ops

@MainActor final class CinemaAI: ObservableObject {
    private let vault = AIVault(directory: DevelopmentChannel.support.appendingPathComponent("ai/secrets", isDirectory: true))
    let audit: AIAudit
    private let ledger: ActionLedger?
    private var grant = UUID()
    /// 1.5.0 多模态：screenshot 工具产生、等待随下一轮模型请求发送的图片。
    private let screenshotQueue = ScreenshotQueue()
    @Published private(set) var uncertain = 0
    private let downloads: CinemaDownloadAdapter
    let shell = CinemaAutomation()
    private let device = UUID(), session = UUID()
    private var work: Task<Void, Never>?
    private var current: TurnKey?
    private var phoneEmit: RemoteAIHub.Emit?
    private weak var remote: CinemaRemoteService?
    /// 首页语音 / AI 自设唤醒的本轮同意：语音按钮点击或它此前被授权创建的唤醒都构成本轮同意，
    /// 但 AI 页的「同意发送」复选没有勾。execute 的 authorized 对本地轮读的是 consent；
    /// 这个标志只服务该轮，回合结束/取消/失败都必须清掉。
    private var voiceTurnAuthorized = false
    private var isPhone: Bool { current.map { $0.device != device } ?? false }
    private var authorized: Bool {
        guard isPhone, let current else { return consent || voiceTurnAuthorized }
        return remote?.isRunning == true && remote?.devices.contains { $0.id == current.device && remote?.phoneAllowsAI($0) == true } == true
    }
    func bind(_ service: CinemaRemoteService) {
        remote = service
        service.onAccessRevoked = { [weak self] id in
            guard let self else { return }
            if self.current?.device == id { self.cancel() }
            Task { try? await self.ledger?.revoke(id) }
        }
        service.aiHub.handler = { [weak self] request, emit in
            guard let self else { emit(.failed, "服务不可用"); return }
            let key = TurnKey(device: request.device, session: self.session, request: request.request)
            switch request.op {
            case .send:
                guard !self.busy, self.saved, self.secret.isEmpty, self.endpoint != nil else {
                    emit(.failed, "请先在 Mac 保存配置或等待当前任务完成。"); return
                }
                self.phoneEmit = emit
                self.send(phone: (key, request.text))
            case .cancel: if self.current == key { self.cancel() }
            case .decide, .resume: break
            }
        }
    }
    private var engine: TurnEngine?
    private var engineEndpoint: AIEndpoint?
    private var enginePrompt = ""
    private var engineSystem = ""
    /// 1.5.0.15：当前 AI 会话的上下文（最后一次成功回执的完整 user/assistant/tool 记录）。
    /// 不落盘（应用重启清空），但跨用户轮、跨 prompt/engine 重建与 Mac/手机共用。
    private var conversation: [AIMessage] = []
    let prompts: PromptEditorModel
    let tools = CinemaToolSettings()
    lazy var workspace = WorkspacePanelModel(ledger: ledger, device: device, session: session)
    private var player: UUID?
    private let preferences = UserDefaults.standard
    @Published var address: String
    @Published var model: String
    @Published var secret = ""
    @Published var kind: AIProtocol
    var endpointHint: String {
        switch kind {
        case .openAI: "API 根地址或完整地址，例如 https://api.deepseek.com、https://api.deepseek.com/v1 或 https://api.deepseek.com/v1/chat/completions"
        case .gemini: "API 根地址，例如 https://generativelanguage.googleapis.com/v1beta"
        case .claude: "API 根地址或完整地址，例如 https://api.anthropic.com 或 https://api.anthropic.com/v1/messages"
        }
    }
    /// Preview of where the request will actually be sent. Only the request URL is resolved;
    /// `address` and the API-key account binding stay exactly what the user saved.
    var resolvedRequestAddress: String? { endpoint?.requestURL.absoluteString }
    @Published var text = ""
    @Published var consent = false
    @Published var busy = false
    @Published var status = "尚未发送请求。"
    @Published var answer = ""
    @Published var results: [String] = []
    @Published var records: [AIAudit.Row] = []
    @Published var confirmRemoval = false
    /// 供首页语音控制器判断上一轮是否正常拿到完整模型回复；取消/错误均保持 false。
    @Published private(set) var lastTurnWasSuccessful = false
    /// Anonymous rows as `list_downloads` last showed them in this turn (max 20). A later
    /// `download_action` index must still name the same task and paused state, or it is refused.
    private var downloadListing: [CinemaAutomation.DownloadTarget]?
    /// AI 自设的计时器/事件唤醒/预设指令。只存在本机应用目录；触发后自动开始一轮 AI。
    private let wakeupFile: URL
    private var wakeups: [AISelfWakeup] = []
    private var wakeupLoop: Task<Void, Never>?

    init(downloads: CinemaDownloadAdapter, directory: URL) {
        self.downloads = downloads
        wakeupFile = directory.deletingLastPathComponent().appendingPathComponent("wakeups.json")
        prompts = PromptEditorModel(directory: directory.deletingLastPathComponent().appendingPathComponent("prompts"))
        audit = AIAudit(directory: directory)
        ledger = try? ActionLedger(directory: directory.deletingLastPathComponent().appendingPathComponent("ledger"))
        address = preferences.string(forKey: "ai.dev.url") ?? ""
        model = preferences.string(forKey: "ai.dev.model") ?? ""
        kind = AIProtocol(rawValue: preferences.string(forKey: "ai.dev.protocol") ?? "") ?? .openAI
        if let data = try? Data(contentsOf: wakeupFile),
           let saved = try? JSONDecoder().decode([AISelfWakeup].self, from: data) {
            wakeups = saved
        }
        wakeupLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                guard let self else { return }
                await self.evaluateWakeups()
            }
        }
    }

    private var endpoint: AIEndpoint? {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return try? AIEndpoint(url: url, model: model, kind: kind)
    }
    var saved: Bool {
        guard let endpoint else { return false }
        return endpoint.url.absoluteString == preferences.string(forKey: "ai.dev.url") && endpoint.model == preferences.string(forKey: "ai.dev.model") && kind.rawValue == (preferences.string(forKey: "ai.dev.protocol") ?? AIProtocol.openAI.rawValue)
    }

    func save(remove: Bool = false) {
        guard !busy, let endpoint else { status = AIError.configuration.localizedDescription; return }
        let value = secret, vault = vault
        // Conversation contains provider-specific parts (e.g. Gemini function parts); never
        // reuse it after switching endpoint/kind/model. Same-endpoint key save keeps it.
        if remove || endpoint != engineEndpoint { conversation = [] }
        secret = ""; consent = false; busy = true; engine = nil
        Task {
            defer { busy = false }
            do {
                try await Task.detached {
                    if remove { try vault.remove(for: endpoint) }
                    else if value.isEmpty { _ = try vault.key(for: endpoint) }
                    else { try vault.save(value, for: endpoint) }
                }.value
                if remove {
                    status = "已移除此地址的密钥。"
                    if saved { preferences.removeObject(forKey: "ai.dev.url"); preferences.removeObject(forKey: "ai.dev.model") }
                } else {
                    preferences.set(endpoint.url.absoluteString, forKey: "ai.dev.url")
                    preferences.set(endpoint.model, forKey: "ai.dev.model")
                    preferences.set(endpoint.kind.rawValue, forKey: "ai.dev.protocol")
                    status = "已保存。未测试连接。"
                }
            } catch { status = "无法保存或读取密钥。密钥存在本机应用目录里，不使用钥匙串。请确认地址有效后重新粘贴一次。" }
        }
    }

    func refresh() async {
        records = (try? await audit.recent()) ?? []
        uncertain = (try? await ledger?.uncertain().count) ?? 0
    }
    var canWrite: Bool { ledger != nil }
    func cancel() { grant = UUID(); voiceTurnAuthorized = false; work?.cancel() }
    /// Explicit recovery path for a long conversation (and `AIError.limit` also clears it).
    var conversationIsEmpty: Bool { conversation.isEmpty }
    func clearConversation() {
        guard !busy else { return }
        conversation = []; engine = nil; lastTurnWasSuccessful = false
        status = "已清空上下文历史。"
    }
    func leave() {
        secret = ""; consent = false; downloadListing = nil
        workspace.clear(); if !isPhone { cancel() }
    }

    private func send(test: Bool = false, phone: (TurnKey, String)? = nil,
                      voiceText: String? = nil, autoText: String? = nil) {
        guard !busy, saved, secret.isEmpty,
              phone != nil || voiceText != nil || autoText != nil || consent, let endpoint else { return }
        voiceTurnAuthorized = voiceText != nil || autoText != nil
        let query = phone?.1 ?? (test ? "请只回复 OK" : (voiceText ?? autoText ?? text))
        let key = phone?.0 ?? TurnKey(device: device, session: session, request: UUID())
        current = key
        grant = UUID()
        lastTurnWasSuccessful = false
        // 1.5.0 全授权：默认把全部（未被用户停用的）工具提供给模型；手机与本机同一套。
        let allowed = CinemaToolAccess(isTest: test,
                                       disabled: Set(CinemaTool.allCases.filter { !tools.enabled($0) })).allowed()
        let prompt: String
        do { prompt = test ? "" : try prompts.rendered(route: shell.route, tools: allowed, isPhone: isPhone) }
        catch {
            status = "提示词无法渲染，请在本机检查模板。"
            phoneEmit?(.failed, status); phoneEmit = nil; current = nil
            consent = false
            voiceTurnAuthorized = false
            return
        }
        let system = prompts.systemPromptForTurn()
        if engine == nil || engineEndpoint != endpoint || enginePrompt != prompt || engineSystem != system {
            enginePrompt = prompt
            engineEndpoint = endpoint
            engineSystem = system
            let vault = vault
            let provider = OpenAIProvider(endpoint: endpoint, prompt: prompt, system: system) { try vault.key(for: $0) }
            let screenshots = screenshotQueue
            engine = TurnEngine(provider: provider, execute: { [weak self] key, command in
                guard let self else { throw AIError.unavailable }
                return try await self.execute(key, command: command)
            }, attachments: { _, command in
                guard command.tool == .screenshot else { return [] }
                return await screenshots.take()
            })
        }
        guard let engine else { voiceTurnAuthorized = false; return }
        player = shell.playback?.generation
        busy = true; status = "正在等待模型回复…"; answer = ""; results = []
        work = Task {
            defer {
                current = nil; busy = false; work = nil; player = nil; consent = false
                voiceTurnAuthorized = false
                downloadListing = nil; phoneEmit = nil
            }
            let finalizer = TaskFinalizer(taskID: key.request, policy: .background, lease: nil, temporary: [])
            var reason = TaskFinalizer.Reason.failure
            do {
                try await audit.record(key, event: .requested)
                let reply = try await engine.send(key, text: query, allowed: allowed,
                                                  conversation: test ? [] : conversation) { [self] piece in
                    await self.append(piece, key: key)
                }
                if !test, reply.issue == nil, !reply.context.isEmpty { conversation = reply.context }
                answer = reply.text
                if let issue = reply.issue { status = issue.localizedDescription }
                else {
                    reason = .success
                    status = test ? "已收到模型响应。" : "对话结束。实际操作以本机回读为准。"
                    lastTurnWasSuccessful = true
                }
            } catch is CancellationError {
                reason = .cancelled; status = "已取消。已生效的操作不自动撤销。"
            } catch let error as AIError {
                if error == .timedOut { reason = .timeout }
                if error == .denied { reason = .denied }
                if error == .limit, !conversation.isEmpty {
                    // Context can exceed 128k after a large history; clear it so the next user
                    // message can be answered instead of permanently failing.
                    conversation = []; self.engine = nil
                    status = error.localizedDescription + " 已清空上下文历史，请重新发送。"
                } else { status = error.localizedDescription }
            } catch { status = "无法记录请求，未继续执行。" }
            _ = finalizer.finish(reason, current: nil)
            do { try await audit.record(key, event: reason == .success ? .finished : reason == .cancelled ? .cancelled : .failed) }
            catch { status += " 审计写入失败。" }
            phoneEmit?(reason == .success ? .done : .failed, status)
            await refresh()
        }
    }

    func send(test: Bool = false) { send(test: test, phone: nil) }

    /// 首页语音按钮的预检：配置、密钥、当前任务都在本机判断，不访问网络。
    /// 返回 nil 才允许请求麦克风；否则给出可读的修复提示。
    func voiceUnavailableReason() -> String? {
        guard !busy else { return "AI 正在处理其他任务，请稍候再试。" }
        guard let endpoint else {
            return "请先在管理窗口 → AI 助手填写 HTTPS 服务地址和模型并点「保存至本机」。"
        }
        guard saved else {
            return "AI 服务地址或模型有未保存的修改，请先到管理窗口 → AI 助手点「保存至本机」。"
        }
        guard secret.isEmpty else {
            return "AI 页有尚未保存的 API Key，请先保存或清空后再用语音。"
        }
        guard (try? vault.key(for: endpoint)) != nil else {
            return "请先在管理窗口 → AI 助手粘贴并保存 API Key，再使用语音。"
        }
        return nil
    }

    /// 首页语音按钮的入口。首页麦克风点击与「点一下即同意发送本条转写」的提示共同构成
    /// 本轮同意，因此这里不要求 AI 页的逐轮勾选；其余预检与文字输入完全一致。
    /// - Returns: nil 表示已开始本轮；否则返回给用户看的原因。
    @discardableResult
    func sendVoice(_ transcript: String) -> String? {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "没有识别到有效的语音指令。" }
        guard text.utf8.count <= 8192 else { return "这条语音转成的文字太长了，请缩短指令。" }
        if let reason = voiceUnavailableReason() { return reason }
        // 本地小模型可能把同音字写错（例如“快进”写成“快近”）。只给模型一个理解提示，
        // 不改写用户原文；模型仍必须按现有工具权限与回读规则执行。
        let ask = text + "\n\n（这是本机离线语音识别的转写，可能有同音字或数字书写误差。请结合当前影院状态和可用工具，推断并执行最接近的指令；不确定时先简短询问。）"
        send(voiceText: ask)
        return nil
    }

    // MARK: - AI 自设计时器 / 事件唤醒 / 预设指令

    /// Runs on the main actor once per second while the app is alive. It only starts a turn when
    /// the app is idle and the AI configuration is usable. Scheduled work is lost neither when the
    /// current turn is busy nor across a restart (wakeups.json survives).
    private func evaluateWakeups() async {
        guard !busy, !wakeups.isEmpty else { return }
        // Re-bootstrap/fresh read before judging download completion. After a restart the cache
        // can still be empty for a moment; that must not look like "everything finished".
        if wakeups.contains(where: { $0.kind == .event && $0.event == "downloads_finished" }) {
            await downloads.refresh()
        }
        // Phone-created wakeups inherit no authority after that paired device is removed or its
        // AI permission is revoked. Fail closed; local wakeups (owner == device) are unaffected.
        let before = wakeups.count
        wakeups.removeAll { wakeup in
            let owner = wakeup.owner ?? device
            if owner == device { return false }
            guard let remote else { return false } // not bound yet; re-check on a later tick
            return !remote.devices.contains { $0.id == owner && $0.allowsAI }
        }
        if wakeups.count != before { try? persistWakeups() }
        guard !wakeups.isEmpty else { return }
        let now = Date()
        var ready: Int?
        var armedChanged = false
        for index in wakeups.indices {
            var wakeup = wakeups[index]
            switch wakeup.kind {
            case .timer, .selfPrompt:
                if let due = wakeup.dueAt, due <= now { ready = index }
            case .event:
                if wakeup.event == "playback_ended" {
                    let phase = shell.playback?.phase
                    if !wakeup.armedPlayback {
                        if let phase, phase != "ended", phase != "failed" {
                            wakeup.armedPlayback = true
                            wakeups[index] = wakeup
                            armedChanged = true
                        }
                    } else if phase == "ended" || phase == nil {
                        ready = index
                    }
                } else if wakeup.event == "downloads_finished" {
                    // isActive includes seeding; "finished" must use isFinished (seeding,
                    // pendingMigrate and migrated all count as finished here).
                    let byID = Dictionary(downloads.snapshot().map { ($0.id, $0) },
                                          uniquingKeysWith: { _, latest in latest })
                    let watched = wakeup.watchedDownloads ?? []
                    // Only an explicitly finished task counts (seeding/pendingMigrate/migrated
                    // are isFinished). Missing/not-yet-loaded entries must NOT look finished.
                    if !watched.isEmpty, watched.allSatisfy({ byID[$0]?.isFinished == true }) { ready = index }
                }
            }
            if ready != nil { break }
        }
        if armedChanged { try? persistWakeups() }
        guard let ready, voiceUnavailableReason() == nil else { return }
        let wakeup = wakeups.remove(at: ready)
        try? persistWakeups()
        send(autoText: "【自动唤醒 · \(wakeup.label)】\n" + wakeup.prompt)
    }

    private func registerSelfWakeup(kind: String, seconds: Int, event: String,
                                    prompt: String, label: String, owner: UUID) async throws -> String {
        guard wakeups.count < 64 else { throw AISelfWakeupError.tooMany }
        guard let wakeKind = AISelfWakeup.Kind(rawValue: kind) else { throw AISelfWakeupError.invalid }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AISelfWakeupError.invalid }
        let title = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback: String = switch wakeKind {
        case .timer: "AI 计时器"
        case .selfPrompt: "AI 预设指令"
        case .event: event == "playback_ended" ? "播放结束" : "下载完成"
        }
        let name = title.isEmpty ? fallback : String(title.prefix(60))
        let now = Date()
        var wakeup = AISelfWakeup(id: UUID(), kind: wakeKind, prompt: text, label: name,
                                 createdAt: now, dueAt: nil, event: nil,
                                 watchedDownloads: nil, armedPlayback: false, owner: owner)
        let timing: String
        switch wakeKind {
        case .timer:
            wakeup.dueAt = now.addingTimeInterval(TimeInterval(seconds))
            timing = "\(seconds) 秒后"
        case .selfPrompt:
            wakeup.dueAt = now.addingTimeInterval(TimeInterval(seconds))
            timing = seconds == 0 ? "本轮结束后" : "\(seconds) 秒后"
        case .event:
            wakeup.event = event
            switch event {
            case "playback_ended":
                let phase = shell.playback?.phase
                wakeup.armedPlayback = phase != nil && phase != "ended" && phase != "failed"
                timing = "播放结束后"
            case "downloads_finished":
                await downloads.refresh()
                let active = downloads.snapshot().filter { $0.isActive && !$0.isFinished }
                    .map(\.id).sorted()
                guard !active.isEmpty else { throw AISelfWakeupError.noActiveDownloads }
                wakeup.watchedDownloads = active
                timing = "正在进行的下载全部完成（isFinished）后"
            default: throw AISelfWakeupError.invalid
            }
        }
        wakeups.append(wakeup)
        do { try persistWakeups() }
        catch {
            wakeups.removeLast()
            throw AISelfWakeupError.storage
        }
        return "已设置唤醒 #\(wakeup.id.uuidString.prefix(8)) · \(name)：\(timing)给 AI 发送预设指令。当前待触发 \(wakeups.count) 项。"
    }

    private func persistWakeups() throws {
        try FileManager.default.createDirectory(at: wakeupFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(wakeups)
        try data.write(to: wakeupFile, options: .atomic)
    }

    private func append(_ piece: String, key: TurnKey) {
        if key == current && !Task.isCancelled { answer += piece; phoneEmit?(.delta, piece) }
    }

    private func execute(_ key: TurnKey, command: CinemaCommand) async throws -> String {
        try await audit.record(key, tool: command.tool, event: .intent)
        try Task.checkCancellation()
        guard key == current, authorized, tools.enabled(command.tool) else { throw AIError.denied }
        var value = ""
        var failure: String?
        func describe(_ error: Error) -> String {
            if let issue = error as? CinemaAutomation.Issue { return issue.errorDescription ?? issue.localizedDescription }
            if let ai = error as? AIError { return ai.localizedDescription }
            return error.localizedDescription
        }
        switch command {
        case .appState: value = shell.appStateSummary()
        case .playback:
            if let summary = await shell.playbackSummary() { value = summary }
            else { value = "当前没有可控制的文件播放器。" }
        case .downloads:
            let snapshot = downloads.snapshot()
            downloadListing = shell.downloadTargets(control: downloads)
            let rows = snapshot.prefix(20).enumerated().map { index, item in
                "任务 \(index + 1)：\(item.stateText) \(Int(item.progress * 100))%"
            }
            value = (["下载快照：\(snapshot.count) 项，最多显示 20 项"] + rows).joined(separator: "\n")
        case .setPaused(let paused):
            guard let ledger, let player else { throw AIError.denied }
            let binding = ActionLedger.Binding(device: key.device, session: session, request: key.request,
                                               effect: paused ? .pause : .resume, target: player, grant: grant)
            try await ledger.consume(binding)
            if !(key == current && authorized && grant == binding.grant
                 && shell.playback?.generation == player && !Task.isCancelled) {
                try? await ledger.abandon(binding)
                throw Task.isCancelled ? CancellationError() : AIError.denied
            }
            do {
                try await shell.setPaused(paused, expected: player)
                value = paused ? "已确认暂停" : "已确认播放"
            } catch CinemaAutomation.Issue.unavailable {
                try? await ledger.abandon(binding)
                results.append("未确认播放状态：播放器不可用、已更换或未及时响应。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                throw AIError.denied
            } catch {
                try? await ledger.complete(binding, confirmed: false)
                results.append("未确认播放状态：播放器不可用、已更换或未及时响应。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                if Task.isCancelled { throw CancellationError() }
                throw AIError.denied
            }
            try await ledger.complete(binding, confirmed: true)
        case .seekPlayback(let delta):
            guard let ledger, let player else { throw AIError.denied }
            let digest = Data(SHA256.hash(data: Data("seek_playback:\(delta)".utf8)))
            let binding = ActionLedger.Binding(device: key.device, session: session, request: key.request,
                                               effect: .seek, target: player, grant: grant, parameterDigest: digest)
            try await ledger.consume(binding)
            // Bound to the generation captured at turn start. Any change in the consume window is
            // refused before `PlaybackCoordinator.seek(toMs:)` is queued and closed as cancelled.
            if !(key == current && authorized && grant == binding.grant
                 && shell.playback?.generation == player && !Task.isCancelled) {
                try? await ledger.abandon(binding)
                throw Task.isCancelled ? CancellationError() : AIError.denied
            }
            do {
                let receipt = try await shell.seek(bySeconds: delta, expected: player)
                value = "已确认跳转：进度 \(receipt.fromMs / 1000) → \(receipt.readbackMs / 1000) 秒"
                    + "（目标 \(receipt.targetMs / 1000) 秒，回读容差 ±\(receipt.toleranceMs / 1000) 秒）"
            } catch CinemaAutomation.Issue.changed {
                // `seek` throws `.changed` only before the seek is queued: player swapped/exited.
                try? await ledger.abandon(binding)
                results.append("未执行跳转：播放器已更换或退出。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                throw AIError.denied
            } catch CinemaAutomation.Issue.unavailable {
                // Pre-dispatch: no controllable phase, unknown duration, or a clamped no-op.
                try? await ledger.abandon(binding)
                results.append("未执行跳转：当前播放器不可定位，或进度已在可跳转边界。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                throw AIError.denied
            } catch {
                // The seek was queued: anything short of a confirmed readback stays `unknown`.
                try? await ledger.complete(binding, confirmed: false)
                results.append("未确认跳转：未在限定时间内回读到目标位置，请先查看播放器实际进度。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                if Task.isCancelled { throw CancellationError() }
                throw AIError.denied
            }
            try await ledger.complete(binding, confirmed: true)
        case .downloadAction(let index, let pause):
            guard let ledger else { throw AIError.denied }
            let target: CinemaAutomation.DownloadTarget
            do { target = try shell.downloadTarget(index: index, control: downloads) }
            catch {
                results.append("未执行：下载列表中没有第 \(index) 项。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                throw AIError.denied
            }
            // If the model saw a listing this turn, the index must still name the same task in
            // the same paused state; a reordered/disappeared/changed list fails explicitly.
            if let listing = downloadListing,
               !(listing.indices.contains(index - 1) && listing[index - 1] == target) {
                results.append("未执行：下载列表已变化，请重新查询后再操作。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                throw AIError.denied
            }
            let digest = Data(SHA256.hash(data: Data(
                "download_action:\(target.index):\(pause ? 1 : 0):\(target.id):\(target.paused ? 1 : 0):\(target.finished ? 1 : 0)".utf8)))
            let binding = ActionLedger.Binding(device: key.device, session: session, request: key.request,
                                               effect: pause ? .downloadPause : .downloadResume,
                                               target: downloadBindingTarget(target.id), grant: grant,
                                               parameterDigest: digest)
            try await ledger.consume(binding)
            // Preflight before dispatch: permission, grant, turn and the same anonymous row.
            let recheck = try? shell.downloadTarget(index: index, control: downloads)
            if !(key == current && authorized && grant == binding.grant
                 && !Task.isCancelled && recheck == target) {
                try? await ledger.abandon(binding)
                throw Task.isCancelled ? CancellationError() : AIError.denied
            }
            do {
                let receipt = try await shell.controlDownload(target, pause: pause, control: downloads)
                if receipt.changed {
                    value = "已确认\(pause ? "暂停" : "继续")下载列表第 \(index) 项（\(receipt.stateText)）"
                } else {
                    value = "下载列表第 \(index) 项已处于\(pause ? "暂停" : "进行")状态，未重复操作。"
                }
            } catch CinemaAutomation.Issue.changed {
                // `controlDownload` throws `.changed` only before pause/resume is called.
                try? await ledger.abandon(binding)
                results.append("未执行：下载列表已变化，请重新查询后再操作。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                throw AIError.denied
            } catch CinemaAutomation.Issue.outOfRange {
                try? await ledger.abandon(binding)
                results.append("未执行：下载列表中没有第 \(index) 项。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                throw AIError.denied
            } catch {
                // pause/resume was called: without a confirming snapshot readback, stay `unknown`.
                try? await ledger.complete(binding, confirmed: false)
                results.append("未确认下载状态：任务可能已消失、状态未变化或未及时响应，请先查看下载页。")
                try? await audit.record(key, tool: command.tool, event: .failed)
                if Task.isCancelled { throw CancellationError() }
                throw AIError.denied
            }
            try await ledger.complete(binding, confirmed: true)
        case .addDownload(let magnet):
            do {
                try await downloads.addMagnet(magnet)
                let snapshot = downloads.snapshot()
                value = "已提交磁力链接下载，当前下载列表 \(snapshot.count) 项。"
            } catch { failure = "发起下载失败：\(describe(error))" }
        case .openURL(let url):
            do { value = try await shell.openURL(url) } catch { failure = "打开网址失败：\(describe(error))" }
        case .browserSearch(let query):
            do { value = try await shell.browserSearch(query) } catch { failure = "B 站搜索失败：\(describe(error))" }
        case .browserState:
            value = shell.browserState()
        case .browserAction(let action):
            do { value = try await shell.browserAction(action) } catch { failure = "浏览器操作失败：\(describe(error))" }
        case .goHome:
            do { value = try await shell.goHome() } catch { failure = "返回首页失败：\(describe(error))" }
        case .audioAction(let action):
            do { value = try await shell.audioAction(action) } catch { failure = "声音操作失败：\(describe(error))" }
        case .workspaceAction(let action, let path, let text):
            do { value = try await workspace.aiWorkspaceAction(action: action, path: path, text: text) }
            catch { failure = "工作区操作失败：\(describe(error))" }
        case .memoryAction(let action, let noteKey, let text):
            do { value = try shell.memoryAction(action, key: noteKey, text: text) }
            catch { failure = "记忆操作失败：\(describe(error))" }
        case .webFetch(let url):
            do { value = try await shell.webFetch(url) } catch { failure = "联网抓取失败：\(describe(error))" }
        case .runCommand(let command):
            if let refusal = CinemaAutomation.selfControlRefusal(for: command) {
                // 1.5.0.31：不让 AI 用 osascript/open 启动 MacTheater 自身（会解析到旧版客户端）。
                failure = refusal
            } else {
                do { value = try await shell.runCommand(command) } catch { failure = "命令执行失败：\(describe(error))" }
            }
        case .mouseAction(let action, let x, let y, let count, let dy):
            do { value = try await shell.mouseAction(action, x: x, y: y, count: count, dy: dy) }
            catch { failure = "鼠标操作失败：\(describe(error))" }
        case .keyboardAction(let action, let text, let k):
            do { value = try await shell.keyboardAction(action, text: text, key: k) }
            catch { failure = "键盘操作失败：\(describe(error))" }
        case .gamepadButton(let button):
            do { value = try await shell.gamepadButton(button) }
            catch { failure = "模拟手柄按键失败：\(describe(error))" }
        case .pinHomeCard(let url, let title):
            do { value = try await shell.pinHomeCard(urlString: url, title: title) }
            catch { failure = "固定到主屏幕卡片失败：\(describe(error))" }
        case .screenshot:
            do {
                let data = try await shell.screenshotJPEG()
                await screenshotQueue.add(AIImage(data: data, mimeType: "image/jpeg"))
                value = "已截屏（JPEG \(data.count) 字节），作为图片附件随下一轮模型请求发送。"
            } catch { failure = "截屏失败：\(describe(error))（可能缺少屏幕录制权限）" }
        case .contextUsage, .compressContext:
            failure = "上下文工具由对话引擎直接处理。"
        case .scheduleWakeup(let wakeKind, let seconds, let event, let prompt, let label):
            do { value = try await registerSelfWakeup(kind: wakeKind, seconds: seconds, event: event,
                                                      prompt: prompt, label: label, owner: key.device) }
            catch { failure = "设置唤醒失败：\(describe(error))" }
        case .getMediaMap:
            value = shell.mediaMapSummary()
        case .searchMedia(let query):
            value = shell.searchMedia(query)
        case .searchNASFiles(let queries, let kind, let limit):
            value = shell.searchNASFiles(queries: queries, kind: kind, limit: limit)
        case .playMedia(let id):
            do { value = try await shell.playMedia(id: id) }
            catch { failure = "播放媒体失败：\(describe(error))" }
        case .openSite, .readText, .writeText, .createFolder:
            failure = "该旧工具已停用；请使用 open_url 或 workspace。"
        }
        if let failure {
            let text = "未执行：\(failure)"
            results.append(text)
            phoneEmit?(.result, text)
            try? await audit.record(key, tool: command.tool, event: .failed)
            return text
        }
        results.append(value)
        phoneEmit?(.result, value)
        try await audit.record(key, tool: command.tool, event: .verified)
        return value
    }

    /// Binding.target is a UUID: derive a stable opaque ID from the selected task so ledger
    /// rows cannot be correlated to a downloaded name/path and never reuse the player UUID.
    private func downloadBindingTarget(_ id: String) -> UUID {
        let digest = SHA256.hash(data: Data(("download:" + id).utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

struct CinemaAIView: View {
    @ObservedObject var ai: CinemaAI
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("模型服务") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("协议", selection: $ai.kind) {
                            ForEach(AIProtocol.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                        }.pickerStyle(.segmented)
                        .onChange(of: ai.kind) { _, _ in
                            ai.address = ""; ai.model = ""; ai.secret = ""; ai.consent = false
                        }
                        TextField(ai.endpointHint, text: $ai.address)
                        if let actual = ai.resolvedRequestAddress,
                           actual != ai.address.trimmingCharacters(in: .whitespacesAndNewlines) {
                            Text("实际请求地址：\(actual)").font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        TextField("模型名称", text: $ai.model)
                        SecureField("API Key · 留空使用已保存在本机的密钥（不使用钥匙串；以前存在钥匙串里的需要重新粘贴一次）", text: $ai.secret)
                        HStack {
                            Button("保存至本机", action: { ai.save() })
                            Button("移除当前地址的密钥", role: .destructive) { ai.confirmRemoval = true }
                            Text(ai.saved ? "已保存配置" : "请先保存配置").foregroundStyle(.secondary)
                        }
                    }.textFieldStyle(.roundedBorder).padding(8)
                }.disabled(ai.busy)
                DisclosureGroup("工具权限与参数预演") {
                    CinemaToolPanel(model: ai.tools).disabled(ai.busy)
                }
                PromptEditor(model: ai.prompts).disabled(ai.busy)
                DisclosureGroup("本地工作区（读写删 · 空间上限）") {
                    WorkspacePanel(model: ai.workspace).disabled(ai.busy)
                }
                GroupBox("本机助手 · 128k 上下文（可压缩）") {
                    VStack(alignment: .leading, spacing: 10) {
                        if !ai.canWrite { Text("任务账本不可用：播放/下载等账本操作可能被拒绝。").foregroundStyle(.orange) }
                        if ai.uncertain > 0 { Text("\(ai.uncertain) 项操作结果待核对（最多显示 100 项），不会自动重试。").foregroundStyle(.orange) }
                        Toggle("同意发送本次输入、已启用的提示词，以及本轮工具读取到的页面/窗口状态、进度、下载列表、工作区文本、记忆便条、网页内容、命令输出和截图至上述服务", isOn: $ai.consent).disabled(ai.busy)
                        Text("工具默认全部开启（可在上方「工具权限与参数预演」逐个停用）；默认拥有本机全部操作授权，执行结果以本机回读为准。")
                            .font(.caption).foregroundStyle(.secondary)
                        TextField("例如：下载到哪了？", text: $ai.text, axis: .vertical).lineLimit(2...5).textFieldStyle(.roundedBorder)
                        HStack {
                            Group {
                                Button("发送") { ai.send() }.buttonStyle(.borderedProminent).disabled(ai.text.isEmpty)
                                Button("测试连接（发送 OK 请求）") { ai.send(test: true) }
                            }.disabled(!ai.saved || !ai.secret.isEmpty || !ai.consent || ai.busy)
                            Button("清空上下文") { ai.clearConversation() }.disabled(ai.busy || ai.conversationIsEmpty)
                            if ai.busy { ProgressView().controlSize(.small); Button("取消") { ai.cancel() } }
                        }
                        Text(ai.status).foregroundStyle(.secondary)
                        if !ai.results.isEmpty { Text("本机回读").bold(); Text(verbatim: ai.results.joined(separator: "\n")).textSelection(.enabled) }
                        if !ai.answer.isEmpty { Text("模型回复").bold(); Text(verbatim: ai.answer).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                AuditPanel(audit: ai.audit)
            }.padding(.trailing, 8)
        }.task { await ai.refresh() }.onDisappear { ai.leave() }
        .onChange(of: ai.address) { _, _ in ai.consent = false; ai.secret = "" }
        .onChange(of: ai.model) { _, _ in ai.consent = false }
        .alert("移除当前地址保存在本机的密钥？", isPresented: $ai.confirmRemoval) {
            Button("移除", role: .destructive) { ai.save(remove: true) }; Button("取消", role: .cancel) {}
        }
    }
}


/// 1.5.0 多模态：截图工具产生、等待 TurnEngine 的 attachments 钩子取走的图片（线程安全）。
private actor ScreenshotQueue {
    private var images: [AIImage] = []
    func add(_ image: AIImage) { images.append(image) }
    func take() -> [AIImage] { defer { images.removeAll() }; return images }
}

/// One AI-created wakeup. Persisted under `ai/wakeups.json`; prompts are user-visible text,
/// never API keys. Event watchers carry only the baseline IDs/flags they need.
private struct AISelfWakeup: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case timer, selfPrompt = "self_prompt", event
    }
    let id: UUID
    let kind: Kind
    let prompt: String
    let label: String
    let createdAt: Date
    var dueAt: Date?
    var event: String?
    var watchedDownloads: [String]?
    var armedPlayback: Bool
    /// Source paired-device/local device UUID; nil entries are treated as local for backward
    /// compatibility. Phone wakeups are dropped once that device loses allowsAI.
    var owner: UUID?
}

private enum AISelfWakeupError: Error, LocalizedError {
    case invalid, tooMany, noActiveDownloads, storage
    var errorDescription: String? {
        switch self {
        case .invalid: "唤醒参数无效。"
        case .tooMany: "待触发的唤醒已达 64 项上限，请等待部分触发后再设置。"
        case .noActiveDownloads: "当前没有正在进行的下载；无法设置「下载完成后」唤醒，可改用计时器或稍后再试。"
        case .storage: "无法保存唤醒计划，请检查本机应用目录可否写入。"
        }
    }
}
