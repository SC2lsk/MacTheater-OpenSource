// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import ContractKit
import Foundation
import CoreFoundation
import SwiftUI

/// UI-only preferences. No OS defaults, NAS secrets, production configuration or state writes.
@MainActor public final class T18ShellModel: ObservableObject {
    @Published public private(set) var page = T18Page.none
    @Published public private(set) var language: String
    @Published public private(set) var device = T18DeviceStatus()
    @Published public private(set) var report: T18StateReport?
    @Published private(set) var verifiedAt: Date?
    @Published private(set) var verifyFailed = false
    @Published private(set) var busy = false
    @Published private(set) var stateMessage: String?
    @Published private(set) var section: T18Section?
    /// 本地文件授权由宿主注入；设置页只提供“全部只读/读写”，目录级管理仍在管理窗口。
    public var localFiles: (any MTLocalFileAccessControlling)?
    @Published private(set) var cursor = 0
    private(set) var wizardVisit = UUID()
    @Published var step = 0 { didSet { wizardVisit = UUID() } }
    @Published var wizardCursor = 0
    @Published var padTested = false
    @Published var notice: String?
    /// 宿主（main.swift）在设置动作失败时回写提示；notice 本身是 internal。
    public func hostNotice(_ text: String) { notice = text }
    @Published public private(set) var largeText: Bool
    @Published public private(set) var swappedButtons: Bool
    /// Apply exactly once at the semantic input boundary; never change keyboard fallbacks.
    public func mapped(_ event: MTInputEvent) -> MTInputEvent {
        guard swappedButtons else { return event }; switch event { case .confirm: return .back; case .back: return .confirm; default: return event }
    }
    public var connectNAS: (() -> Void)?, requestExit: (() -> Void)?, requestUninstall: (() -> Void)?
    /// 1.5.0：「重启并回到管理菜单」——清掉已进入主界面的标记并重新拉起 app（只显示管理窗口）。
    public var requestRestartToManagement: (() -> Void)?
    /// Opens the separate management window from the settings list (mouse/keyboard path).
    public var openManagement: (() -> Void)?
    /// Opens the host's LAN pairing/device management surface.
    public var openRemoteManagement: (() -> Void)?
    /// Host-injected embedded phone-remote card (`RemotePhoneCardView`). The card itself calls
    /// activate on appear (auto-start + pairing code) and deactivate on disappear.
    @Published public var remoteCardView: AnyView?
    /// Phone-remote service rows in Settings → 手机遥控. The host wires these to the shared card
    /// model; each returns the notice text to show. `nil` means the service is not connected.
    public var remoteStartService: (@MainActor () async -> String)?
    public var remoteStopService: (@MainActor () async -> String)?
    public var remoteRefreshPairing: (@MainActor () async -> String)?
    public var backend: T18StateBackend? { didSet { invalidateRead(); report = nil; verifiedAt = nil; verifyFailed = false; stateMessage = nil } }
    let displayPicker = CinemaDisplayPicker()
    public var displayBackend: CinemaDisplayBackend? { didSet { displayPicker.configure(displayBackend) } }
    private var displaySubscription: AnyCancellable?
    public var audioBackend: T18AudioBackend?
    /// 观看记录开关（首页卡片）；由外壳注入与会话共用的同一个存储。
    var watchHistory: (any T18WatchHistoryToggle)? {
        didSet { historySubscription = watchHistory?.toggleChanges.sink { [weak self] in self?.objectWillChange.send() } }
    }
    private var historySubscription: AnyCancellable?
    /// Injected by the app host; absent means the UI falls back to the player software-volume path.
    public var systemVolumeBackend: T18SystemVolumeBackend?
    @Published private(set) var audioSnapshot: T18AudioSnapshot?
    @Published public private(set) var systemVolumePercent: Int?
    /// 当前 UI 音量实际控制的那一层（系统硬件音量 / 播放器软件音量）。快捷菜单和音频页用它如实标注。
    @Published public private(set) var volumeKind: T18VolumeKind = .systemHardware
    @Published public private(set) var systemVolumeBusy = false
    private var systemVolumeRead = UUID()
    /// 宿主是否提供了带控制面的回读；旧注入式后端只有百分比，按“系统音量”标注。
    private var volumeKindKnown: Bool { systemVolumeBackend?.readVolume != nil }
    /// 当前 UI 音量的控制面名称。系统硬件音量与播放器软件音量在用户听感上是同一条音量。
    public var volumeControlLabel: String {
        guard systemVolumeBackend != nil else { return t("播放器软件音量", "Player software volume") }
        return volumeKind == .playerSoftware
            ? t("播放器软件音量", "Player software volume")
            : t("系统音量", "System volume")
    }
    /// 快捷菜单可直接使用的“控制面 + 档位/百分比”文本；未读到百分比时不编造数字。
    public var volumeControlSummary: String {
        guard let percent = systemVolumePercent else { return volumeControlLabel + " " + "—" }
        let level = MTVolumeScale.levelIndex(percent: percent)
        return volumeControlLabel + " " + "\(level)/\(MTVolumeScale.maxLevel)" + " · " + "\(percent)%"
    }
    @Published private var outputPicker = false
    private var previousOutput: String?
    public func openAudioOutputPicker() {
        guard page != .wizard, !busy else { return }
        leaveSettings(); page = .settings; section = .audio; outputPicker = true; audioSnapshot = nil; loadAudio(); refreshSystemVolume()
    }
    public func openAudioSettings() {
        guard page != .wizard else { return }
        leaveSettings(); page = .settings; section = .audio; audioSnapshot = nil; loadAudio(); refreshSystemVolume()
    }
    /// Read the actual output level and control plane; read failures leave the previous value untouched.
    func refreshSystemVolume() {
        guard let backend = systemVolumeBackend else { systemVolumePercent = nil; return }
        let token = UUID(); systemVolumeRead = token
        Task { [weak self] in
            if let readVolume = backend.readVolume {
                guard let reading = try? await readVolume(), (0...100).contains(reading.percent),
                      let self, self.systemVolumeRead == token else { return }
                self.systemVolumePercent = reading.percent
                self.volumeKind = reading.kind
            } else {
                guard let value = try? await backend.read(), (0...100).contains(value),
                      let self, self.systemVolumeRead == token else { return }
                self.systemVolumePercent = value
                self.volumeKind = .systemHardware
            }
        }
    }
    /// One explicit user step. MTApp's backend writes CoreAudio/journal or the player software
    /// volume and shows the read-back HUD. A software fallback must never surface as an
    /// "unsupported device" failure, so the backend always returns a read-back percentage.
    @discardableResult
    func stepSystemVolume(increase: Bool) async -> Int? {
        guard let backend = systemVolumeBackend, !systemVolumeBusy else { return nil }
        systemVolumeRead = UUID() // Any in-flight read is older than this user gesture.
        systemVolumeBusy = true; defer { systemVolumeBusy = false }
        do {
            if let stepVolume = backend.stepVolume {
                let reading = try await stepVolume(increase)
                guard (0...100).contains(reading.percent) else {
                    notice = t("无法确认音量，请检查输出设备后重试。", "Could not confirm volume. Check the output device and retry.")
                    return nil
                }
                systemVolumePercent = reading.percent
                volumeKind = reading.kind
                return reading.percent
            }
            let value = try await backend.step(increase)
            guard (0...100).contains(value) else {
                notice = t("无法确认音量，请检查输出设备后重试。", "Could not confirm volume. Check the output device and retry.")
                return nil
            }
            systemVolumePercent = value
            volumeKind = .systemHardware
            return value
        } catch {
            notice = error.localizedDescription
            return nil
        }
    }
    private func adjustSystemVolume(increase: Bool) {
        guard systemVolumeBackend != nil else { return }
        Task { [weak self] in _ = await self?.stepSystemVolume(increase: increase) }
    }
    func loadAudio(_ change: T18AudioChange? = nil, choose target: String? = nil) {
        guard section == .audio, !busy else { return }
        guard let backend = audioBackend else { notice = unavailable; return }
        let uid = audioSnapshot?.uid, id = UUID(); token = id; busy = true; notice = nil
        operation = Task { [weak self] in
            do {
                let value: T18AudioSnapshot
                if let target, let uid, let select = backend.select {
                    try Task.checkCancellation()
                    value = try await select(uid,target)
                } else if let change, let uid { value = try await backend.change(uid, change) }
                else { value = try await backend.read() }
                guard let self, token == id else { return }
                audioSnapshot = value
                if let target, target != uid, value.uid == target { previousOutput = uid }
                if target != nil { refreshSystemVolume() }
                if outputPicker, let current = value.uid { cursor = choices.firstIndex { $0.id == "route:" + current } ?? 0 }
            } catch {
                guard let self, token == id else { return }
                audioSnapshot = nil; notice = t("无法确认音频输出或保存偏好。请刷新后重试。", "Could not confirm output or save preferences. Refresh and retry.")
            }
            guard let self, token == id else { return }; busy = false; operation = nil
            cursor = min(cursor, choices.count - 1)
        }
    }
    public let alerts = T18AlertCenter()
    private let defaults: UserDefaults?
    private var pendingWizard: Bool
    private var completed: Bool, wizardReturn = T18Page.none
    private var padCheckOnly = false
    private static func markers(in prefs: UserDefaults?) -> (completed: Bool, pending: Bool) {
        func boolean(_ object: Any?) -> Bool? {
            guard let n = object as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
            return n.boolValue
        }
        let pending = prefs?.object(forKey:"t18.wizardPending")
        // Missing pending is normal for older *completed* installations. A malformed pending
        // value or a pending/completed conflict is not proof that onboarding finished.
        let unfinished = pending != nil && boolean(pending) != false
        return (boolean(prefs?.object(forKey:"t18.wizardCompleted")) == true && !unfinished, unfinished)
    }
    /// Hardware launch and an existing shell's hardware edge share the same policy. No config-file
    /// existence, saved NAS login or OS observation substitutes for a persisted completion marker.
    /// Returns true only if it is safe to select Home. Never restarts an unfinished active step.
    @discardableResult public func prepareForHardwareWake() -> Bool {
        if let defaults {
            let flags = Self.markers(in:defaults); completed = flags.completed; pendingWizard = flags.pending
        }
        guard !completed || pendingWizard else { return true }
        if !pendingWizard { defaults?.set(true,forKey:"t18.wizardPending"); pendingWizard = true }
        if page != .wizard || padCheckOnly {
            leaveSettings(); page = .none; openWizard()
        }
        wizardReturn = .none // Hardware-required onboarding cannot escape to a previous Settings page.
        return false
    }
    private var token = UUID(), operation: Task<Void, Never>?
    public init(defaults: UserDefaults? = UserDefaults(suiteName: Bundle.main.infoDictionary?["MTDevelopmentRevision"] == nil ? "MacTheater.M13.Preferences" : "MacTheater.Development.M13.Preferences"), backend: T18StateBackend? = nil) {
        self.defaults = defaults; self.backend = backend
        self.language = defaults?.string(forKey: "t18.language") == "en" ? "en" : "zh"
        self.swappedButtons = defaults?.bool(forKey:"t18.swapConfirmBack") ?? false
        self.largeText = defaults?.bool(forKey: "t18.largeText") ?? false
        let flags = Self.markers(in: defaults); self.pendingWizard = flags.pending; self.completed = flags.completed
        displaySubscription = displayPicker.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    public func updateStatus(_ status: T18DeviceStatus) { device = status }
    /// Output resolution changes must replace only the display line, not wipe unrelated status.
    public func updateDisplay(_ text: String) {
        device = .init(network: device.network, nas: device.nas, cacheWritableBytes: device.cacheWritableBytes,
                       downloads: device.downloads, temperatureC: device.temperatureC, display: text,
                       audio: device.audio, gamepad: device.gamepad, input: device.input)
    }
    /// Called only when the host discovered a new configuration. Old installations without a pending marker do not migrate.
    public func beginNewConfigWizard() {
        pendingWizard = true; completed = false
        defaults?.set(true, forKey: "t18.wizardPending"); defaults?.set(false, forKey: "t18.wizardCompleted")
        openWizard()
    }
    public func resumePendingWizard() { if pendingWizard { openWizard() } }
    public func startIfNeeded() { if !completed, page == .none { openWizard() } }
    public func openSettings() { guard page == .none else { return }; leaveSettings(); page = .settings }
    public func openWizard() { guard page != .wizard else { return }; displayPicker.close(); wizardReturn = page; padCheckOnly = false; step = 0; wizardCursor = 0; padTested = false; notice = nil; page = .wizard }
    var canCancelWizard: Bool { page == .wizard && wizardReturn == .settings }
    func cancelWizard() {
        guard canCancelWizard else {
            notice = t("这是第一步。请完成向导后进入首页；NAS 可以稍后设置。", "This is the first step. Finish setup to enter Home; you can set up NAS later."); return
        }
        page = .settings; notice = nil
    }
    func finishWizard() {
        guard page == .wizard, step == 3, padTested else { return }
        if !padCheckOnly {
            if let defaults {
                defaults.set(true, forKey: "t18.wizardCompleted"); defaults.removeObject(forKey: "t18.wizardPending")
                guard defaults.synchronize(), Self.markers(in:defaults).completed else {
                    defaults.set(true,forKey:"t18.wizardPending"); defaults.set(false,forKey:"t18.wizardCompleted")
                    completed = false; pendingWizard = true; notice = t("向导完成状态未能保存，请重试。", "Could not save setup completion. Please retry."); return
                }
            }
            completed = true; pendingWizard = false
        }
        page = wizardReturn
    }
    func setLanguage(_ value: String) { language = value == "en" ? "en" : "zh"; defaults?.set(language, forKey: "t18.language") }
    func t(_ zh: String, _ en: String) -> String { language == "en" ? en : zh }
    public func present(_ alert: MTAlert, playing: Bool) { alerts.playbackChanged(playing); alerts.present(alert) }
    public func playbackChanged(_ playing: Bool) { alerts.playbackChanged(playing) }
    public func handle(_ event: MTInputEvent) -> Bool {
        if alerts.handle(event) { return true }
        if displayPicker.origin == .settings, page == .settings { return displayPicker.handle(event) }
        switch page {
        case .none: return false
        case .wizard: wizardInput(event)
        case .settings:
            switch event {
            case .move(.up), .key(.up): cursor = max(0, cursor-1)
            case .move(.down), .key(.down): cursor = min(cursor+1, max(0, choices.count-1))
            case .confirm, .key(.enter): if choices.indices.contains(cursor) { choices[cursor].action() }
            case .back, .key(.escape), .key(.backspace): goBack()
            default: break
            }
        }
        return true
    }
    func title(_ s: T18Section) -> String { switch s {
        case .display: t("显示", "Display"); case .audio: t("音频", "Audio"); case .nas: t("网络与 NAS", "Network & NAS"); case .local: t("本地文件", "Local files"); case .pad: t("手柄", "Controller"); case .input: t("输入与语言", "Input & language"); case .state: t("系统状态", "System status"); case .about: t("关于影院", "About MacTheater"); case .remote: t("手机遥控", "Phone remote")
    } }
    /// Explicit Home navigation abandons the visible form without marking calibration complete.
    func dismissForManagementHome() { leaveSettings(); page = .none }
    func goBack() { if outputPicker { openAudioSettings(); return }; if let s = section { leaveSettings(); cursor = s.rawValue } else { leaveSettings(); page = .none } }
    private func leaveSettings() { displayPicker.close(); outputPicker = false; invalidateRead(); section = nil; cursor = 0; stateMessage = nil; notice = nil }
    private func invalidateRead() { token = UUID(); operation?.cancel(); operation = nil; busy = false }
    var unavailable: String { t("暂无信息", "Not available") }
    var summary: String {
        switch section {
        case nil: return t("管理影院偏好、设备和系统状态", "Cinema preferences, devices and system status")
        case .display: return t("当前输出规格：", "Current display output: ") + (device.display ?? unavailable)
        case .audio:
            guard let a = audioSnapshot else { return t("读取影院输出设备与偏好", "Read cinema output and preferences") }
            let hardware = a.output.map { "\($0) · \(a.sampleRate ?? 0) Hz · \(a.channels ?? 0) ch" } ?? unavailable
            let available = a.devices.joined(separator: "、")
            let systemUI = systemVolumeBackend != nil
            let level = systemUI
                ? (systemVolumePercent.map { "\(MTVolumeScale.levelIndex(percent: $0))/\(MTVolumeScale.maxLevel)（\($0)%）" } ?? "—")
                : "\(Int((a.volume * 100).rounded()))%"
            let volumeLine = (systemUI ? volumeControlLabel : t("影院音量", "Cinema volume"))
                + " \(level) · " + t("声音延迟", "Audio delay") + " \(a.delayMs) ms"
            // 如实标注：同一个音量键在不同输出设备上控制的是不同的层。
            let modeNote: String?
            if systemUI && volumeKindKnown {
                switch volumeKind {
                case .systemHardware:
                    modeNote = t("此输出有可写的系统硬件音量：音量键按 0–30 档调节系统音量（0 档=0%、15 档=50%、30 档=100%），播放器软件音量保持 100%（0% 时强制静音）。",
                                 "This output has system hardware volume: volume keys adjust it on a 0–30 scale (0 = 0%, 15 = 50%, 30 = 100%); player software volume stays at 100% (forced to 0% at 0%).")
                case .playerSoftware:
                    modeNote = t("此输出没有可写的系统硬件音量：音量键按 0–30 档调节播放器软件音量（0 档即静音、30 档即满音量）。",
                                 "This output has no writable system hardware volume: volume keys adjust the player software volume on the same 0–30 scale (0 is silent, 30 is full).")
                }
            } else { modeNote = nil }
            let liveLabel = systemUI && volumeKind == .systemHardware
                ? t("播放器软件音量回读", "Player software volume readback")
                : t("播放器回读", "Player readback")
            let live = a.liveVolume.map { v in liveLabel + " \(Int((v*100).rounded()))% / \(a.liveDelayMs.map(String.init) ?? "—") ms · \(a.pcm ?? "—")" }
                ?? t("当前无播放器回读；偏好在此设备下次播放时生效。", "No player readback; settings apply on next playback with this device.")
            if outputPicker {
                return t("当前 Mac 输出：", "Current Mac output: ") + (a.output ?? unavailable) + "\n"
                    + t("选择后会更改整个 Mac 的媒体输出。要恢复，请选回原设备；音量会按该输出记录的方式重新应用（系统硬件音量或播放器软件音量），不改变提示音或输入设备。",
                        "Selecting changes the Mac’s media output. Select the original device to restore it. Volume is reapplied per that output’s record (system hardware or player software volume); alerts and input devices are unchanged.")
            }
            var lines = [t("系统当前输出：", "System output: ") + hardware,
                         t("可用输出：", "Available: ") + available,
                         volumeLine]
            if let modeNote { lines.append(modeNote) }
            lines.append(live)
            return lines.joined(separator: "\n")
        case .nas: return t("网络：", "Network: ") + (device.network ?? unavailable) + "　 NAS: " + (device.nas ?? unavailable)
        case .local:
            guard let localFiles else { return t("本地文件授权未装配", "Local file access is not connected") }
            let entries = localFiles.grants
            guard !entries.isEmpty else {
                return t("还没有授权任何文件夹。插入的外置磁盘会自动以只读方式出现在「本地文件」；也可以在这里授权。",
                         "No folder is authorized yet. Mounted external disks appear read-only under Local files; you can also authorize here.")
            }
            let writable = entries.filter { $0.mode == .readWrite }.count
            return t("已授权 ", "Authorized ") + "\(entries.count)" + t(" 个位置 · 读写 ", " locations · writable ") + "\(writable)"
                + t("。外置磁盘自动只读；目录级授权在管理窗口。", ". External disks are read-only automatically; per-folder grants are in the management window.")
        case .pad: return t("手柄：", "Controller: ") + (device.gamepad ?? unavailable)
        case .input: return t("当前输入：", "Current input: ") + (device.input ?? unavailable)
        case .about: return "MacTheater · " + t("个人家庭影院", "Personal home cinema")
        case .remote: return t("手机上方是投射画面，下方是遥控器：原生界面显示 Xbox 手柄，打开浏览器自动变触摸板（单指移动光标、轻点确认、双指上下滑滚动，触摸板右侧上下摇杆也能滚动），只留 A、B、菜单、音量加减、Mac 静音、手机静音和画面全屏键。下方常驻文字输入框，输入法候选在手机键盘候选栏；全屏键会横屏全屏播放画面；画面可直接上下滑动滚动，左右滑动在文件列表翻页、浏览器前进后退、播放器快进退、图片浏览器切换图片；图片浏览器里小白点或 B 返回、A 下一张、X 上一张。小白点可拖动、轻点返回。点按画面时，网页/光标界面先把虚拟光标移到点按处再按 A，原生界面直接点击（黑边点击忽略）。进入软件先提示录屏授权；进入本页自动开启服务并显示配对二维码，与 Mac 连接同一局域网后扫码即可配对。", "The projected picture is on top and the remote is below: an Xbox controller on native screens; opening the browser turns it into a touchpad (drag to move the cursor, tap to confirm, two-finger swipe or the vertical stick on its right scrolls) keeping only A, B, Menu, volume, Mac mute, phone mute and fullscreen. A text input box stays below with IME candidates in the phone keyboard bar; fullscreen plays the picture in landscape; swiping directly on the picture scrolls vertically, while horizontal swipes turn pages in file lists, go back/forward in the browser, seek in the player and change images in the image reader (white dot or B goes back, A next, X previous). Drag the translucent white dot and tap it to go back. Tapping the picture moves the virtual cursor to that point and presses A in web/cursor UIs, or clicks directly in native UIs (letterbox taps are ignored). Screen-recording permission is prompted when entering the app; opening this page starts the service and shows a pairing QR code; join the same LAN and scan it to pair.")
        case .state:
            if let r = report { return t("已核对 \(r.checked) 项 · 跳过 \(r.skipped) 项 · 漂移 \(r.drifts.count) 项", "Checked \(r.checked) · skipped \(r.skipped) · drift \(r.drifts.count)") + "\n" + t("最近快照：", "Latest snapshot: ") + (r.latestSnapshot ?? t("无数据", "No data")) }
            return backend == nil ? unavailable : t("尚无核验结果", "No verification result yet")
        }
    }
    var choices: [T18Choice] {
        guard let section else {
            var items: [T18Choice] = T18Section.allCases.map { s in .init("section-\(s.rawValue)", title(s)) { self.section = s; self.cursor = 0; self.notice = nil; if s == .state { self.refresh() } else if s == .audio { self.audioSnapshot = nil; self.loadAudio(); self.refreshSystemVolume() } } }
            if let open = openManagement {
                items.append(.init("management", t("打开管理窗口（网络与 NAS、电源、模块）…", "Open management window (network & NAS, power, modules)…")) {
                    self.dismissForManagementHome(); open()
                })
            }
            return items
        }
        var items: [T18Choice] = []
        switch section {
        case .display:
            if displayBackend != nil { items.append(.init("display-mode",t("分辨率与刷新率…","Resolution & refresh rate…")) { self.displayPicker.open(.settings,language:self.language) }) }
            if let history = watchHistory {
                items.append(.init("watch-history", t("首页「观看记录」：", "Home “Watch history”: ") + (history.enabled ? t("开", "On") : t("关", "Off"))) {
                    do { try history.setEnabled(!history.enabled) }
                    catch { self.notice = self.t("无法保存观看记录设置，请重试。", "Could not save the watch history setting. Please retry.") }
                })
            }
            items.append(.init("text", t("设置与向导大字：", "Large settings & wizard text: ") + (largeText ? t("开", "On") : t("关", "Off"))) { self.largeText.toggle(); self.defaults?.set(self.largeText, forKey: "t18.largeText") })
        case .nas: items.append(.init("nas", t("选择 NAS 设备", "Choose a NAS device")) { self.configureNAS() })
        case .local:
            guard let localFiles else {
                items.append(.init("local-unavailable", t("本地文件授权未装配", "Local file access is not connected")) {})
                break
            }
            items.append(.init("local-read-only", t("全部本地文件：只读", "All local files: read-only")) {
                self.grantLocal(.readOnly, via: localFiles)
            })
            items.append(.init("local-read-write", t("全部本地文件：读写", "All local files: read-write")) {
                self.grantLocal(.readWrite, via: localFiles)
            })
            items.append(.init("local-refresh", t("刷新授权列表", "Refresh grants")) {
                localFiles.reload(); self.objectWillChange.send()
            })
            if let open = openManagement {
                items.append(.init("local-management", t("打开管理窗口（目录级授权）…", "Open management (per-folder grants)…")) {
                    self.dismissForManagementHome(); open()
                })
            }
        case .input: items.append(.init("language", "简体中文 / English") { self.setLanguage(self.language == "zh" ? "en" : "zh") })
        case .remote:
            items.append(.init("remote-start", t("开启手机遥控服务", "Start phone remote service")) { self.runRemoteService(self.remoteStartService) })
            items.append(.init("remote-stop", t("停止手机遥控服务", "Stop phone remote service")) { self.runRemoteService(self.remoteStopService) })
            items.append(.init("remote-refresh", t("刷新配对二维码", "Refresh pairing QR code")) { self.runRemoteService(self.remoteRefreshPairing) })
            items.append(.init("remote-management", t("打开连接手机页面", "Open the phone connection page")) {
                if let open = self.openRemoteManagement { self.dismissForManagementHome(); open() }
                else { self.notice = self.t("手机遥控管理尚未装配。", "Phone remote management is not connected.") }
            })
            items.append(.init("remote-help", t("查看连接说明", "Connection instructions")) {
                self.notice = self.t("手机与 Mac 需连接同一局域网。进入本页会自动开启手机遥控服务并直接显示配对二维码；用手机相机扫码配对（10 分钟内有效、仅可使用一次，过期或配对成功后自动显示下一张）。手机上方是影院画面，下方默认是 Xbox 手柄遥控器；在 Mac 打开内置浏览器后自动变成触摸板：单指移动光标、轻点确认、双指上下滑滚动，只保留 A、B、菜单、音量加减、Mac 静音、手机静音和画面全屏键。两种模式下方都有文字输入框，手机键盘候选栏正常显示；全屏键会横屏全屏播放画面；画面可直接上下滑动滚动，左右滑动在文件列表翻页、浏览器前进后退、播放器快进退、图片浏览器切换图片；图片浏览器里小白点或 B 返回、A 下一张、X 上一张。触摸板右侧的上下摇杆也能滚动。小白点始终保留，可拖动、轻点返回。点按画面时，网页/光标界面先把虚拟光标移到点按处再按 A，原生界面直接在点按处点击，黑边点击忽略。进入软件时若未授权录屏会先提示。受 DRM 保护的视频可能无法显示在远程画面中。",
                                     "The phone and Mac must be on the same LAN. Opening this page starts the phone remote service and shows a pairing QR code directly; scan it with the phone camera (valid for 10 minutes, single use; a fresh code appears automatically after expiry or a successful pairing). The cinema picture is on top with an Xbox controller remote below; opening the built-in browser on the Mac turns the remote into a touchpad (drag to move the cursor, tap to confirm, two-finger swipe to scroll) keeping only A, B, Menu, volume, Mac mute, phone mute and fullscreen. A text input box stays below in both modes with IME candidates in the phone keyboard bar; fullscreen plays the picture in landscape; swiping directly on the picture scrolls vertically, while horizontal swipes turn pages in file lists, go back/forward in the browser, seek in the player and change images in the image reader (white dot or B goes back, A next, X previous). The vertical stick on the right of the touchpad also scrolls. The translucent white dot stays visible, draggable, and taps to go back. Tapping the picture moves the virtual cursor to that point and presses A in web/cursor UIs, or clicks directly in native UIs; letterbox taps are ignored. Screen-recording permission is prompted when entering the app. DRM-protected video may not appear in the remote picture.")
            })
        case .pad:
            items.append(.init("buttons", t("交换确认与返回：", "Swap confirm and back: ") + (swappedButtons ? t("开", "On") : t("关", "Off"))) { self.swappedButtons.toggle(); self.defaults?.set(self.swappedButtons, forKey:"t18.swapConfirmBack") })
            items.append(.init("test", t("测试手柄按键", "Test controller buttons")) { self.openWizard(); self.padCheckOnly = true; self.step = 3 })
        case .audio:
            if outputPicker {
                if let a = audioSnapshot {
                    for row in a.outputs {
                        let sameName = a.outputs.filter { $0.name == row.name }.count > 1
                        let label = row.name + (sameName ? " · " + row.uid : "")
                        let marker = row.uid == a.uid ? t("✓ 当前 · ", "✓ Current · ") : (row.uid == previousOutput ? t("原输出 · ", "Previous · ") : "")
                        items.append(.init("route:" + row.uid, marker + label) {
                            if row.uid != a.uid, self.audioBackend?.select != nil { self.loadAudio(choose: row.uid) }
                            else { self.loadAudio() }
                        })
                    }
                }
                items.append(.init("audio-refresh", t("刷新设备列表", "Refresh devices")) { self.loadAudio(); self.refreshSystemVolume() })
                items.append(.init("back", t("返回", "Back")) { self.goBack() }); return items
            }
            if audioBackend?.select != nil { items.append(.init("audio-output-picker", t("切换 Mac 输出设备…", "Change Mac output device…")) { self.openAudioOutputPicker() }) }
            items.append(.init("audio-refresh", t("刷新当前输出", "Refresh output")) { self.loadAudio(); self.refreshSystemVolume() })
            if systemVolumeBackend != nil {
                let label = volumeControlLabel
                items.append(.init("audio-quieter", label + " " + t("−1 档", "−1 level")) { self.adjustSystemVolume(increase: false) })
                items.append(.init("audio-louder", label + " " + t("+1 档", "+1 level")) { self.adjustSystemVolume(increase: true) })
            } else if let a = audioSnapshot, a.uid != nil {
                items.append(.init("audio-quieter", t("影院音量 −5%", "Cinema volume −5%")) { self.loadAudio(.volume(-0.05)) })
                items.append(.init("audio-louder", t("影院音量 +5%", "Cinema volume +5%")) { self.loadAudio(.volume(0.05)) })
            }
            if let a = audioSnapshot, a.uid != nil {
                for (id, text, action) in [("earlier", t("声音提前 25 ms", "Audio earlier by 25 ms"), T18AudioChange.delay(-25)),
                                           ("later", t("声音延后 25 ms", "Audio later by 25 ms"), .delay(25))] {
                    items.append(.init("audio-" + id, text) { self.loadAudio(action) })
                }
            }
        case .state:
            items.append(.init("refresh", t("重新核验", "Verify again")) { self.refresh() })
            for key in report?.drifts ?? [] { items.append(.init("drift:"+key, (backend?.repair == nil ? t("漂移（只读） · ", "Drift (read-only) · ") : t("修复 · ", "Repair · ")) + key) { self.refresh(repair: key) }) }
        case .about:
            items.append(.init("wizard", t("重新运行首启向导", "Run setup again")) { self.openWizard() })
            items.append(.init("restart-management", t("重启并回到管理菜单（下次启动只显示管理窗口）", "Restart to management menu (next launch shows management window)")) {
                if let f = self.requestRestartToManagement { f() } else { self.notice = self.unavailable }
            })
            items.append(.init("exit", t("退户选项", "Exit options")) { if let f = self.requestExit { f() } else { self.notice = self.unavailable } })
            items.append(.init("uninstall", t("卸载选项…", "Uninstall options…")) { if let f = self.requestUninstall { f() } else { self.notice = self.unavailable } })
            // Recently received signals include silent and suppressed events; they never create multiple overlays.
            for entry in alerts.history.suffix(5).reversed() { items.append(.init(entry.id.uuidString, entry.alert.title) { self.notice = entry.alert.detail }) }
        }
        items.append(.init("back", t("返回", "Back")) { self.goBack() }); return items
    }
    /// Runs one async phone-remote service row and publishes its notice on the settings page.
    private func runRemoteService(_ operation: (@MainActor () async -> String)?) {
        guard let operation else {
            notice = t("手机遥控服务尚未装配。", "Phone remote service is not connected.")
            return
        }
        notice = nil
        Task { [weak self] in
            let message = await operation()
            guard let self, self.section == .remote else { return }
            self.notice = message
        }
    }
    private func grantLocal(_ mode: MTLocalFileMode, via access: any MTLocalFileAccessControlling) {
        do {
            try access.grantAll(mode)
            notice = t("已授权全部本地文件（", "Authorized all local files (") + mode.title
                + t("）。系统仍可能单独询问受保护文件夹。", "). macOS may still ask for protected folders.")
        } catch {
            notice = t("授权失败：", "Authorization failed: ") + error.localizedDescription
        }
        objectWillChange.send()
    }
    func configureNAS() { if let f = connectNAS { f() } else { notice = t("设备连接服务不可用，可稍后配置。", "Device setup unavailable; you can configure it later.") } }
    func refresh(repair key: String? = nil) {
        guard !busy, section == .state else { return }
        guard let backend else { stateMessage = unavailable; return }
        if let key { guard report?.drifts.contains(key) == true, backend.repair != nil else { stateMessage = t("此设置仅可查看，无法在影院内修复。", "This setting is read-only in the cinema."); return } }
        busy = true; stateMessage = nil; let id = UUID(); token = id
        operation = Task { [weak self] in
            do {
                if let key, let f = backend.repair { try await f(key) }
                try Task.checkCancellation()
                let result = try await backend.verify()
                guard let self, self.token == id, !Task.isCancelled else { return }
                self.verifiedAt = Date(); self.verifyFailed = false; self.report = result; self.cursor = min(self.cursor, max(0,self.choices.count-1))
                if let key { self.stateMessage = result.drifts.contains(key) ? self.t("复核仍有此漂移", "Drift remains after verification") : self.t("已复核：该漂移消失", "Verified: drift resolved") }
            } catch {
                guard let self, self.token == id, !Task.isCancelled else { return }
                self.verifyFailed = true; self.report = nil; self.cursor = 0; self.stateMessage = self.t("操作失败；无法确认系统状态。", "Operation failed; system status unknown.")
            }
            guard let self, self.token == id else { return }; self.busy = false; self.operation = nil
        }
    }
}
