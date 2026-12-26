// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: main.swift · 责任: ADR-11 角色分流与只读安装探针
import AppKit
import GameController
import SwiftUI
import CryptoKit
import Darwin
import Foundation
import ContractKit
import CoreKit
import M01Power
import M02Display
import M03Audio
import M04Storage
import M05Nas
import M06Library
import M13Shell
import M07Player
import M08Browser
import M14Ops
import M09Input

private enum LaunchFailure: Error { case usage, invalidBaseline, wrongHost }
private func emit(_ text: String, to handle: FileHandle = .standardOutput) {
    try? handle.write(contentsOf: Data((text + "\n").utf8))
}

// 禁止调用有初始化副作用的 StateService、SnapshotStore.init 或默认 StateCLI。
private func verifyInstallBaseline(_ path: String) throws {
    let url = URL(fileURLWithPath: path)
    guard path.hasPrefix("/"), url.lastPathComponent == "S0.json" else { throw LaunchFailure.invalidBaseline }
    func readRegular(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw LaunchFailure.invalidBaseline }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_size <= limit else { throw LaunchFailure.invalidBaseline }
        let data = try file.read(upToCount: limit+1) ?? Data()
        guard data.count == st.st_size else { throw LaunchFailure.invalidBaseline }; return data
    }
    let data = try readRegular(url, limit: 16*1024*1024)
    let sidecar = try readRegular(url.appendingPathExtension("sha256"), limit: 128)
    let rawHash = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    guard String(decoding: sidecar, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == rawHash else { throw LaunchFailure.invalidBaseline }
    let snapshot = try SnapshotStore.decode(data); try snapshot.verify()
    // 历史 schema 中 fileDigest 可选；M14.verify 会校验存在的内封，文件字节侧车始终必需。
    guard snapshot.stage == "S0", snapshot.parent == nil, snapshot.seq >= 0, !snapshot.values.isEmpty else { throw LaunchFailure.invalidBaseline }
    guard snapshot.host.serialHash == StateCapture().capture(keys: []).host.serialHash else { throw LaunchFailure.wrongHost }
    let result = try JSONSerialization.data(withJSONObject: ["ok":true, "id":snapshot.id, "digest":snapshot.digest, "fileSHA256":rawHash], options: .sortedKeys)
    emit(String(decoding: result, as: UTF8.self))
}

@MainActor private final class WindowLifecycle: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// 真正运行 AppKit 的最小状态窗口；不提前实现 M13 全屏焦点或业务界面。
@MainActor private func ui() {
    let app = NSApplication.shared, delegate = WindowLifecycle(); app.delegate = delegate
    app.setActivationPolicy(.regular)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 180), styleMask: [.titled,.closable,.miniaturizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.title = "MacTheater"
    let label = NSTextField(labelWithString: "MacTheater 已就绪\n平台运行时 0.1.0 · UI 服务正常")
    label.alignment = .center; label.frame = NSRect(x: 0, y: 68, width: 500, height: 52)
    window.contentView?.addSubview(label); window.center(); window.makeKeyAndOrderFront(nil)
    let old = signal(SIGTERM, SIG_IGN), oldInt = signal(SIGINT, SIG_IGN)
    let sources = [SIGTERM,SIGINT].map { n in
        let source = DispatchSource.makeSignalSource(signal: n, queue: .main)
        source.setEventHandler { NSApplication.shared.terminate(nil) }; source.resume(); return source
    }
    defer { sources.forEach { $0.cancel() }; signal(SIGTERM, old); signal(SIGINT, oldInt) }
    withExtendedLifetime((delegate, window)) { app.run() }
}

let args = Array(CommandLine.arguments.dropFirst())
guard DevelopmentChannel.prepare(arguments: args) else {
    emit("开发包启动参数未通过开发隔离校验，已拒绝启动（不接管正式服务）。", to: .standardError); exit(EX_USAGE)
}
if args.first == "state" { exit(StateCLI.run(Array(args.dropFirst()))) }
do {
    guard args.isEmpty || (args.first == "--role" && args.count >= 2) else { throw LaunchFailure.usage }
    let role = args.isEmpty ? "ui" : args[1], options = Array(args.dropFirst(2))
    switch role {
    case "game-watch":
        guard DevelopmentChannel.enabled, options.isEmpty else { throw LaunchFailure.usage }
        try await GameCompanion.run()
    case "catalog-tty-trampoline":
        M05ServerCatalog.execTTY(arguments: options)
    case "probe":
        if options == ["--audio"] { emit(String(decoding: try MTAudioProbe.json(), as: UTF8.self)); break }
        if options == ["--private-nas-roles"] { try await CinemaNASBroker.checkPrivateRoles(); break }
        if options == ["--nas-check-saved-catalog"] { try await CinemaNASBroker.probeCurrentCatalog(); break }
        if options.count == 2, options[0] == "--nas-saved-share" { try await CinemaNASBroker.checkSavedShare(options[1]); break }
        if options == ["--nas-file-vault"] { try await M05ServiceRole.runSyntheticFileVaultProbe(); break }
        if options.first == "--display" {
            exit(await DisplayProbeCLI.run(arguments: Array(options.dropFirst())))
        }
        if options.count == 2, options[0] == "--verify-install-baseline" { try verifyInstallBaseline(options[1]); break }
        guard options.isEmpty || options == ["--runtime"] else { throw LaunchFailure.usage }
        let result: [String:Any] = ["ok":true,"role":"probe","rssBytes":ServiceRuntime.currentRSSBytes(),"memoryPressure":ServiceRuntime.memoryPressureLevel()]
        emit(String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
    case "svc-nas", "svc-library", "svc-ops":
        let module = role == "svc-nas" ? "M05" : role == "svc-library" ? "M06" : "M14"
        // 1.5.0.18：开发快照的后台服务默认端口错开 1000（48802/48803/48807），不接管正式 478xx。
        let formalPort: UInt16 = role == "svc-nas" ? 47802 : role == "svc-library" ? 47803 : 47807
        var port: UInt16 = DevelopmentChannel.isolatedServicePort(formalPort)
        if options.first == "--ui-pipe" {
            MTLog.configure(module: module) // Do not interleave the M05 and M06 helpers' log files.
            guard options.count >= 3, options[1] == "--port", let p = UInt16(options[2]), p > 0 else { throw LaunchFailure.usage }
            if role == "svc-nas", options.count == 3 {
                try await M05ServiceRole.runUIPipe(port: p)
            } else if role == "svc-library", options.count == 5, options[3] == "--nas-port", let n = UInt16(options[4]), n > 0 {
                try await CinemaPrivateLibrary.run(port: p, nasPort: n)
            } else { throw LaunchFailure.usage }
            break
        }
        if !options.isEmpty {
            guard options.count == 2, options[0] == "--port", let override = UInt16(options[1]), override > 0 else { throw LaunchFailure.usage }; port = override
        }
        if let state = ProcessInfo.processInfo.environment["MT_SESSION_STATE_FILE"] {
            guard let value = try? String(contentsOfFile: state, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                  ["running", "standby"].contains(value) else { exit(0) }
        }
        MTLog.configure(module: module)
        if role == "svc-nas" {
            do { try await M05ServiceRole.run(port: port) }
            catch { MTLog.error("service.start.failed", ["role":role]); MTLog.flush(); throw error }
            break
        }
        let spec = ServiceSpec(module: module, name: role, port: port,
                               rssBudgetBytes: role == "svc-library" ? 120_000_000 : 90_000_000)
        do {
            let config = try ConfigStore(fileURL: MTConfigPath.fileURL)
            let runtime = ServiceRuntime(spec: spec, config: config, server: HTTPServer(port: port))
            runtime.addCheck { MTCheck(name: "config", ok: true) }
            if role == "svc-library" {
                let database = MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("db/library.sqlite")
                let library = try M06LibraryService(database: database, content: M06DefaultContentLocator())
                runtime.addCheck { await library.healthCheck() }
                runtime.addEventSubscriber { library.subscribe($0) }
                try await runtime.run(onStop: { try await library.shutdown() }) { server in
                    library.registerRoutes(on: server)
                    await library.start()
                }
            } else {
                try await runtime.run { _ in }
            }
        } catch { MTLog.error("service.start.failed", ["role":role]); MTLog.flush(); throw error }
    case "hdmi-lid-watch":
        guard options.isEmpty else { throw LaunchFailure.usage }
        try await HDMILidWatcher.run()
    case "ui":
        // T16/T17 验收探针：不占用影院 UI 租约、不创建正式外壳窗口，只读枚举/本地呈现。
        if options.first == "--probe-gamepad" {
            MTLog.configure(module: "M09")
            MTLog.info("input.probe.start", ["probe": "gamepad"])
            let code = await GamepadProbe.run(arguments: Array(options.dropFirst()))
            MTLog.flush()
            exit(code)
        }
        if options.first == "--probe-keyboard" {
            MTLog.configure(module: "M09")
            MTLog.info("input.probe.start", ["probe": "keyboard"])
            let forwarded = Array(options.dropFirst())
            let probeGamepad: (any M09ActionSource)?
            let liveSource: GamepadInputSource?
            if forwarded.contains("--gamepad") {
                // 只读配置（映射读取不写盘）；手柄输入源显式 start，探针结束后 close。
                let store = try ConfigStore(fileURL: MTConfigPath.fileURL)
                let input = GamepadInputSource(backend: GameControllerBackend(), config: store, log: CoreKitM09Log())
                input.start()
                probeGamepad = input
                liveSource = input
            } else {
                probeGamepad = nil
                liveSource = nil
            }
            let code = await KeyboardProbe.run(arguments: forwarded, gamepad: probeGamepad)
            liveSource?.close()
            MTLog.flush()
            exit(code)
        }
        let autoDisplay: UInt32?
        if options.first == "--auto-home" {
            guard options.count == 2, let id = UInt32(options[1]), id > 0 else { throw LaunchFailure.usage }
            guard HDMILidWatcher.matches(displayID: id) else { exit(0) }
            autoDisplay = id
        } else { autoDisplay = nil }
        guard let presence = CinemaUIPresence(automatic: autoDisplay != nil) else {
            if autoDisplay != nil { exit(0) }
            emit("影院 UI 已在运行，或无法核实本用户窗口状态。", to: .standardError)
            exit(EX_TEMPFAIL)
        }
        defer { withExtendedLifetime(presence) {} }
        // 1.5.0.31：新版本首次启动自动清理旧版本在 LaunchServices 里的登记（旧客户端/旧版重启
        // 解析的根因）；后台执行不阻塞窗口。同一 build 之后启动只读 marker 跳过。
        LaunchServicesMaintenance.scheduleIfNeeded()
        let recovering = options.first == "--recover-game"
        if recovering {
            guard DevelopmentChannel.enabled, options.count == 2, let id = UUID(uuidString: options[1]),
                  GameCompanion.eligible, try GameCompanion.recovery.consume(id) else { exit(EX_TEMPFAIL) }
        } else if DevelopmentChannel.enabled {
            try GameCompanion.recovery.invalidatePrevious()
        }
        if options.count == 2, options[0] == "--play-file" {
            let status = LocalPlaybackCLI.run(path: options[1])
            exit(status)
        }
        let setupAtLaunch = options == ["--connect-nas"]
        let explicitWizard = options == ["--wizard"]
        let normalHome = recovering || options.isEmpty || options == ["--home"] || explicitWizard || autoDisplay != nil
        if options == ["--mock"] || options == ["--files"] || normalHome || setupAtLaunch {
            let missingConfig = WorkspaceHost.isFirstLaunch(MTConfigPath.fileURL)
            let firstLaunch: Bool? = normalHome ? (missingConfig ? true : nil) : false
            var mapping = GamepadMapping.default
            let roots: [Int: FilePageRoot]
            if normalHome {
                // Opening Home never requires a configured source, and cannot mount or start one.
                // First open a valid empty APP config if missing; perform no system/baseline write.
                let config = try ConfigStore(fileURL: MTConfigPath.fileURL)
                mapping = GamepadMapping.load(from:config).mapping
                roots = (try? FilePageRoot.load(from:config)) ?? [:]
            } else if options == ["--files"] {
                do {
                    let config = try ConfigStore(fileURL:MTConfigPath.fileURL)
                    mapping = GamepadMapping.load(from:config).mapping
                    roots = try FilePageRoot.load(from:config)
                }
                catch {
                    emit("文件页未启动：请检查配置 m00.filePageRoots（首页索引、SMB 目录 URI、M05 配置名）。", to: .standardError)
                    exit(EX_CONFIG)
                }
            } else { roots = [:] }
            if setupAtLaunch, !missingConfig { mapping = GamepadMapping.load(from:try ConfigStore(fileURL:MTConfigPath.fileURL)).mapping }
            let volumeHUD = MTSystemVolumeHUD()
            // UI 音量只有一条语义：输出有可写硬件音量时走 M14 journal（硬件权威，mpv 保持 100%），
            // 否则走播放器软件音量（mpv 权威，0% 真静音）。设置页 ±、LB/RB、快捷菜单共用同一绑定。
            let uiVolume = CinemaVolumeBinding.make(player: { CinemaAppAudio.currentPlayer })
            CinemaAppAudio.softwareVolumeProvider = uiVolume
            let remoteStore = try? CinemaRemoteStore(fileURL: DevelopmentChannel.support.appendingPathComponent("remote/secure-store.json"))
            let remote = remoteStore.flatMap { store in
                try? CinemaRemoteService(store: store,
                                         port: DevelopmentChannel.enabled ? 48808 : 47808,
                                         requireTLS: store.value.settings.tlsRequired)
            }
            remote?.onScreenRecordingNeeded = { ScreenRecordingAccess.guide() }
            // Embedded local voice model: one shared actor serves the home mic and the phone AI
            // page, so a slow transcription cannot run twice concurrently on this machine.
            let voiceAssets = LocalVoiceAssets.configuration()
            let voiceTranscriber = voiceAssets.map { LocalVoiceTranscriber(configuration: $0) }
            if let voiceTranscriber { remote?.voiceTranscriber = voiceTranscriber }
            // 1.5.0：上次已生成的自签名证书在启动时只读载入（不生成、不改配置），让已启用的
            // HTTPS 服务重启后自动恢复；进入手机遥控页时仍会按需生成/续期。
            if let remote, remote.requiresTLS, !remote.isSecure { _ = try? remote.loadStoredSelfSignedTLS() }
            // 1.3.1：管理概览/手机遥控页与设置 → 手机遥控页共用同一个配对卡片模型（自动开服务/续码）。
            let remoteCard = remote.map { RemotePairingCardModel(service: $0) }
            let macRemoteMute = CinemaRemoteMute(fileURL: DevelopmentChannel.support.appendingPathComponent("remote/mute-state.json"))
            let unmuteForVolume: @MainActor () async -> Bool = {
                // 状态一致优先：手机/系统/手柄调音量前先解除 Mac 静音，并确认本地与服务端记录一致；
                // 任一环节失败（或无法确认）都返回 false，调用方不得继续抬高音量，避免“出声但 UI 仍静音”。
                let wasMuted = macRemoteMute.muted
                let wasRecovering = macRemoteMute.recoveryPending
                if wasMuted || wasRecovering {
                    // 同态 setMuted(false) 会重试启动遗留/旧设备快照恢复（recoveryPending）；
                    // 恢复未完成时如实抛错，不用旧快照之后的音量改动制造状态漂移。
                    do { guard try await macRemoteMute.setMuted(false) else { return false } }
                    catch { return false }
                }
                guard !macRemoteMute.muted else { return false }
                // remote 为 nil 时只解除本地静音并返回 true；否则在 wasMuted 或服务端仍记录静音时
                // await setMacMuted(false) 并确认服务端状态已同步为未静音。
                if let remote, wasMuted || remote.macMuted {
                    guard await remote.setMacMuted(false), !remote.macMuted else { return false }
                }
                return true
            }
            CinemaBrowserOutputGain.currentLevel = {
                CinemaBrowserOutputGain.audibleLevel(await uiVolume.read())
            }
            let systemVolume = T18SystemVolumeBackend(
                read: { await uiVolume.read().percent },
                step: { increase in
                    do {
                        guard await unmuteForVolume() else { throw CinemaVolumeError.unconfirmed }
                        let reading = try await uiVolume.step(increase: increase)
                        CinemaBrowserOutputGain.publish(CinemaBrowserOutputGain.audibleLevel(reading))
                        if NSApp.isActive { volumeHUD.show(.readBack(percent: reading.percent)) }
                        return reading.percent
                    } catch {
                        if NSApp.isActive { volumeHUD.show(.unavailable) }
                        throw error
                    }
                },
                readVolume: { await uiVolume.read() },
                stepVolume: { increase in
                    do {
                        guard await unmuteForVolume() else { throw CinemaVolumeError.unconfirmed }
                        let reading = try await uiVolume.step(increase: increase)
                        CinemaBrowserOutputGain.publish(CinemaBrowserOutputGain.audibleLevel(reading))
                        if NSApp.isActive { volumeHUD.show(.readBack(percent: reading.percent)) }
                        return reading
                    } catch {
                        if NSApp.isActive { volumeHUD.show(.unavailable) }
                        throw error
                    }
                })
            let previousMonitoring = GCController.shouldMonitorBackgroundEvents
            let organizer = options == ["--mock"] ? nil : CinemaOrganizer(directory: MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("organizer"))
            let games: GameCoordinator? = options == ["--mock"] ? nil : GameCoordinator(
                file: MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("games/catalog.json"),
                suspend: { [weak remote] active in
                    GCController.shouldMonitorBackgroundEvents = active || previousMonitoring
                    remote?.setGameMode(active)
                    organizer?.setGame(active)
                })
            // 手机 HTTP 200 只在 fullySettled（首页可交互且媒体清理已确认）时返回；不再用裸 Bool 冒充成功。
            remote?.requestGameReturn = { [weak games] in await games?.returnToCinema(requireGame: true).fullySettled ?? false }
            let backend = GameControllerBackend(useOptions: UserDefaults.standard.bool(forKey: "game.returnUsesOptions")) { [weak games] in
                games?.emergencyReturn()
            }
            let sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                backend.interruptReturnHolds()
            }
            defer {
                NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
                GCController.shouldMonitorBackgroundEvents = previousMonitoring
                games?.stop()
            }
            let pad: WorkspaceGamepad? = options == ["--mock"] ? nil : WorkspaceGamepad(backend:backend, mapping:mapping, onSystemVolumeStep: { step, instant in
                guard let owner = NSApp?.keyWindow, NSApp.isActive else { return }
                do {
                    guard await unmuteForVolume() else { return }
                    let reading = try await uiVolume.step(increase: step > 0, pressedAt: instant)
                    CinemaBrowserOutputGain.publish(CinemaBrowserOutputGain.audibleLevel(reading))
                    if NSApp.isActive && owner.isKeyWindow { volumeHUD.show(.readBack(percent: reading.percent)) }
                } catch {
                    if NSApp.isActive && owner.isKeyWindow { volumeHUD.show(.unavailable) }
                }
            })
            defer { pad?.close() }
            // 1.3.8 缺陷二：屏幕键盘打开时把手机输入改道到当前键盘会话；关闭后 isActive 立即为 false，
            // 手机输入恢复原有影院/浏览器路由。屏幕键盘由 WorkspaceGamepad 懒创建，故用闭包查询。
            let remoteKeyboard = RemoteKeyboardBridge()
            remoteKeyboard.isPresenting = { [weak pad] in pad?.isScreenKeyboardPresenting ?? false }
            remoteKeyboard.perform = { [weak pad] intent in pad?.performRemoteKeyboard(intent) ?? false }
            // 键盘打开/关闭时补发 `/api/state`：手机据此显示 keyboardOpen 提示并刷新 inputAvailable。
            let broadcastRemoteState: @MainActor () -> Void = { [weak remote] in
                guard let remote else { return }
                Task { @MainActor in await remote.broadcastState() }
            }
            pad?.onKeyboardVisibilityChange = { _ in broadcastRemoteState() }
            // 动作（up/confirm/playPause…）保留 AsyncStream，但每次 yield 都检查返回值：
            // .dropped/.terminated 时 commandHandler 回 ack false，不假成功。
            let remoteInputs = AsyncStream<MTInputEvent>.makeStream(bufferingPolicy: .bufferingOldest(64))
            // 手势（pointer/text/submit/seek）改用自管有界队列：pointer began/ended/click 与 text/submit
            // 永不静默丢失；drag 合并；满时普通事件回 false；finish() 收尾时未处理 completion 回 false。
            let remoteGestures = RemoteGestureQueue.gestures()
            let remoteInputAvailability = RemoteInputAvailability()
            let remoteImage = RemoteImageBridge()
            let remoteBrowser = RemoteBrowserBridge()
            // 1.3.7 手机水平滑动：文件列表/首页翻页与浏览器历史（不走 remoteInputs/手势队列）。
            let remotePage = RemotePageBridge()
            remote?.setPageCropProvider { [weak remoteBrowser] window in
                remoteBrowser?.captureCrop(matching: window)
            }
            if let remote {
                remote.macMuteHandler = { muted in
                    try await macRemoteMute.setMuted(muted)
                }
                remote.commandHandler = { command async -> Bool in
                    switch command {
                    case .setPhoneMuted, .setMacMuted:
                        // 静音开关不依赖影院输入目标（管理窗口/非影院窗口下也可用）。
                        return true
                    case .action(let name):
                        // 1.3.8 缺陷二：屏幕键盘打开时，手机动作优先改道屏幕键盘；键盘上下文不消费的
                        // 动作（menu/playPause/subtitle/audioTrack/stop/openSettings/nextImage 等）静默消费，
                        // 不回退到被键盘遮挡的页面，避免手机弹「操作失败」。
                        if remoteKeyboard.isActive {
                            guard let intent = RemoteKeyboardInput.intent(forAction: name) else { return true }
                            return remoteKeyboard.send(intent)
                        }
                        guard remoteInputAvailability.isAvailable else { return false }
                        // 1.3.7 水平滑动动作：直接走 RemotePageBridge，不进 remoteInputs / RemoteGestureQueue。
                        // pageNext/pagePrev = 下一页/上一页（文件列表与首页；到边界/无翻页页面静默已消费）；
                        // browserForward/browserBack = 浏览器前进/后退（仅浏览器路由）。
                        switch name {
                        case "pageNext": return remotePage.stepPage?(true) ?? false
                        case "pagePrev": return remotePage.stepPage?(false) ?? false
                        case "browserForward": return remotePage.browserHistory?(true) ?? false
                        case "browserBack": return remotePage.browserHistory?(false) ?? false
                        default: break
                        }
                        if name == "pressEnter" {
                            // pressEnter 仍等真实提交结果；队列关闭/保护上限丢弃时立即以 false 结束，不挂起。
                            return await remoteGestures.enqueueAwaitingCompletion(role: .completion) { completion in
                                .submit(completion: completion)
                            }
                        }
                        let event: MTInputEvent?
                        switch name {
                        case "up": event = .move(.up)
                        case "down": event = .move(.down)
                        case "left": event = .move(.left)
                        case "right": event = .move(.right)
                        case "confirm": event = .confirm
                        case "back": event = .back
                        case "menu": event = .menu
                        case "playPause": event = .playPause
                        case "stop": event = .stop
                        case "subtitle": event = .subtitle
                        case "audioTrack": event = .audioTrack
                        case "settings", "openSettings": event = .openSettings
                        case "nextImage", "previousImage":
                            // 图片浏览器自己消费输入，方向键进不了阅读器。这里直接翻页。
                            return remoteImage.step?(name == "nextImage") ?? false
                        default: event = nil
                        }
                        guard let event else { return false }
                        switch remoteInputs.continuation.yield(event) {
                        case .enqueued: return true
                        case .dropped, .terminated: return false
                        @unknown default: return false
                        }
                    case .pointer(let x, let y, let phase):
                        // 1.3.8 缺陷二：键盘打开时触摸板/指针输入被键盘消费，不落到被遮挡页面。
                        if remoteKeyboard.isActive { return true }
                        guard remoteInputAvailability.isAvailable else { return false }
                        let mapped: RemoteGesture.PointerPhase
                        switch phase {
                        case "began": mapped = .down
                        case "ended": mapped = .up
                        case "moved": mapped = .drag
                        default: mapped = .click
                        }
                        let gesture = RemoteGesture.pointer(x: x, y: y, phase: mapped)
                        switch remoteGestures.enqueue(gesture) {
                        case .enqueued, .coalesced: return true
                        case .dropped, .closed: return false
                        }
                    case .tap(let x, let y):
                        // 1.3.8 缺陷二：键盘打开时点按画面被键盘消费（不落到被遮挡页面）。
                        if remoteKeyboard.isActive { return true }
                        // 点按画面：与其它输入命令共用影院目标可用性判定；.tap 是受保护事件（不丢），
                        // 目标不可用/队列关闭时回 ack false。
                        guard remoteInputAvailability.isAvailable else { return false }
                        switch remoteGestures.enqueue(.tap(x: x, y: y)) {
                        case .enqueued, .coalesced: return true
                        case .dropped, .closed: return false
                        }
                    case .text(let text, let backspaces):
                        // 1.3.8 缺陷二：键盘打开时手机文本框/退格直接转发到屏幕键盘，不进手势队列、不挂起；
                        // 空文本且 0 次退格无需投递，同样按已消费回 true。
                        if remoteKeyboard.isActive {
                            if let intent = RemoteKeyboardInput.intent(text: text, backspaces: backspaces) {
                                _ = remoteKeyboard.send(intent)
                            }
                            return true
                        }
                        guard remoteInputAvailability.isAvailable else { return false }
                        // 文本/提交永不挂起：入队失败/队列收尾时立即 completion(false) 并回 false。
                        return await remoteGestures.enqueueAwaitingCompletion(role: .completion) { completion in
                            .text(text, backspaces: backspaces, completion: completion)
                        }
                    case .seek(let delta):
                        // 1.3.8 缺陷二：LB/RB/RT 等在键盘打开时映射为候选翻页/退格；未映射（LT 等）静默消费。
                        if remoteKeyboard.isActive {
                            if let intent = RemoteKeyboardInput.intent(forSeekMs: delta) {
                                _ = remoteKeyboard.send(intent)
                            }
                            return true
                        }
                        guard remoteInputAvailability.isAvailable else { return false }
                        switch remoteGestures.enqueue(.seek(delta)) {
                        case .enqueued: return true
                        case .coalesced, .dropped, .closed: return false
                        }
                    case .cursorMove(let dx, let dy):
                        // 1.3.8 缺陷二：键盘打开时触摸板拖动被键盘消费（不移动被遮挡页面的虚拟光标）。
                        if remoteKeyboard.isActive { return true }
                        // 1.3.6 触摸板单指拖动：只驱动浏览器虚拟光标；不动系统鼠标，也不落入
                        // RemoteGestureRouter 的原生点击/指针路径。非浏览器/不可用返回 false。
                        guard remoteInputAvailability.isAvailable else { return false }
                        return remoteBrowser.moveCursor?(dx, dy) ?? false
                    case .scroll(let dy):
                        // 1.3.8 缺陷二：键盘打开时滚动被键盘消费（不滚动被遮挡页面）。
                        if remoteKeyboard.isActive { return true }
                        // 看图时垂直滑动不注入滚轮，避免打乱缩放/平移。
                        if remoteImage.isOpen?() == true { return true }
                        guard remoteInputAvailability.isAvailable, let window = remoteImage.window?() else { return false }
                        // 1.3.7：浏览器路由改用 window.scrollBy JS（WKWebView 不响应 App 内合成滚轮）；
                        // 正像素=向下滚动/内容向上，与手指上滑、滚动摇杆上推一致。非浏览器/不可用返回 false。
                        let pixels = -dy
                        if await remoteBrowser.scrollBy?(pixels) == true { return true }
                        // 原生界面：RemoteScroll 直接驱动落点最近的 NSScrollView（1.3.7 修复合成滚轮无效）。
                        // 1.3.6：浏览器路由且能拿到虚拟光标窗口坐标时，滚轮投在光标处（触摸板双指滚动）；
                        // 否则回退 1.3.5 的浏览器裁剪区域中心 / 内容中心逻辑。
                        let placement = RemoteScrollPlacement.resolve(
                            cursorWindowPoint: remoteBrowser.cursorWindowPoint?(window),
                            crop: remoteBrowser.logicalCrop(in: window))
                        switch placement {
                        case .cursorWindowPoint(let point):
                            RemoteScroll.send(fingerDY: dy, in: window, windowPoint: point)
                        case .logicalPoint(let point):
                            RemoteScroll.send(fingerDY: dy, in: window, logicalPoint: point)
                        }
                        return true
                    case .volumeDelta(let delta):
                        guard delta.isFinite, delta != 0 else { return false }
                        guard remoteInputAvailability.isAvailable else { return false }
                        // 手机 ±/捏合：先解除 Mac 静音并确认状态同步；失败不得只抬音量而 UI 仍显示静音。
                        guard await unmuteForVolume() else {
                            volumeHUD.show(.unavailable)
                            return false
                        }
                        do {
                            let reading = try await uiVolume.step(increase: delta > 0)
                            CinemaBrowserOutputGain.publish(CinemaBrowserOutputGain.audibleLevel(reading))
                            volumeHUD.show(.readBack(percent: reading.percent))
                            return true
                        } catch {
                            volumeHUD.show(.unavailable)
                            return false
                        }
                    }
                }
                if remote.isEnabled && remote.phoneChannelReady { Task { try? await remote.start() } }
            }
            defer {
                macRemoteMute.restoreHardwareIfNeeded()
                macRemoteMute.close()
                remoteInputs.continuation.finish(); remoteGestures.finish(); remote?.stop(persistEnabled: false)
            }
            let nasHome: CinemaNASHome? = options == ["--mock"] ? nil : CinemaNASHome()
            if let home = nasHome, let pad {
                home.secureText = { [weak pad] in
                    await pad?.present(initial: "", prompt: "输入 NAS 密码", secure: true)
                }
                home.ordinaryText = { [weak pad] initial, prompt, secure in
                    guard !secure else { return nil } // NAS secrets never enter the general text presenter.
                    return await pad?.present(initial: initial, prompt: prompt, secure: false)
                }
            }
            let displayIO = ManualDisplayCG()
            let manualDisplay = CinemaManualDisplay(io: displayIO)
            defer { manualDisplay.close() }
            // Temporary assertions belong to the visible cinema, not the login watcher.
            let awake = CinemaAwakeSession()
            let projectionLog = ProjectionPowerLog()
            defer { awake.stop() }
            let setupNAS: (@MainActor (NSWindow, (@MainActor () -> Void)?, (@MainActor (Bool) -> Void)?) -> Void)?
            let activateNAS: (@MainActor (NSWindow) -> Void)?
            let backgroundNAS: (@MainActor () -> Void)?
            let homeReady: (@MainActor (NSWindow) -> Void)?
            if let home = nasHome {
                setupNAS = { window, deferSetup, verified in
                    if home.hasSavedAccount() { home.activateFromMenu(window, onVerified: verified) }
                    else { home.present(window, deferSetup: deferSetup, onVerified: verified) }
                }
                activateNAS = { window in
                    home.activateFromMenu(window)
                }
                backgroundNAS = nil // V1: no automatic network, mount or credential access.
                if setupAtLaunch {
                    homeReady = { window in
                        if home.hasSavedAccount() { home.activateFromMenu(window) }
                        else { home.present(window) }
                    }
                } else { homeReady = nil }
            } else { setupNAS = nil; homeReady = nil; activateNAS = nil; backgroundNAS = nil }
            let moduleHost = CinemaModuleManagement(root: MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("extensions",isDirectory:true))
            moduleHost.nasHome = nasHome
            let localFileAccess = CinemaLocalFileAccess(store: M04LocalFileAccess(fileURL: DevelopmentChannel.support.appendingPathComponent("LocalFileAccess/grants.json")))
            let localFileManagement = CinemaLocalFileManagement(access: localFileAccess)
            let seedDirectory = BrowserDownloadLocation.seedDirectory
            if options != ["--mock"] {
                do { try BrowserDownloadLocation.prepareSeedDirectory() }
                catch { MTLog.warn("download.seedDirectory.unavailable", [:]) }
            }
            let downloadAdapter = CinemaDownloadAdapter(access: localFileAccess, seedDirectory: seedDirectory)
            organizer?.attach(downloadAdapter)
            defer { organizer?.stop() }
            let downloadManagement = CinemaDownloadManagement(control: downloadAdapter, seedDirectory: seedDirectory)
            let management = nasHome.map {
                CinemaManagementWindow(modules:moduleHost,nas:$0,localFiles:localFileManagement,downloads:downloadManagement,remote:remote,remoteCard:remoteCard)
            }
            management?.ai = CinemaAI(downloads: downloadAdapter, directory: MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("ai/audit"))
            management?.organizer = organizer
            if let remote { management?.ai?.bind(remote) }
            let voiceController: CinemaVoiceController? = management?.ai.map {
                CinemaVoiceController(ai: $0, transcriber: voiceTranscriber)
            }
            // get_playback_state 的只读音量/静音采样：来自本机权威回读（不写状态）。
            // 窗口/输入/键盘来自下面 onRemoteStateReady 注入的同一个 `/api/state` provider；
            // 未接线时状态详情明确显示未知，不推断。
            management?.ai?.shell.setPlaybackEnvironment(volume: { await uiVolume.read().percent },
                                                           muted: { macRemoteMute.muted })
            // 1.5.0 全授权：系统声音（音量步进/静音）与本地记忆便条目录。
            management?.ai?.shell.setAudioControls(step: { increase in
                do {
                    if increase { guard await unmuteForVolume() else { return nil } }
                    let reading = try await uiVolume.step(increase: increase)
                    CinemaBrowserOutputGain.publish(CinemaBrowserOutputGain.audibleLevel(reading))
                    if NSApp.isActive { volumeHUD.show(.readBack(percent: reading.percent)) }
                    return reading.percent
                } catch { return nil }
            }, setMuted: { muted in
                do {
                    guard try await macRemoteMute.setMuted(muted) else { return nil }
                    if let remote { guard await remote.setMacMuted(muted), remote.macMuted == muted else { return nil } }
                    return muted
                } catch { return nil }
            })
            management?.ai?.shell.setMemoryDirectory(MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("ai/memory"))
            // 1.5.1：AI `gamepad` 工具 → 正在运行的 M09 输入源（真实手柄同一条映射/外壳处理路径）。
            management?.ai?.shell.setGamepadSimulator { [weak pad] name in pad?.simulate(buttonName: name) ?? false }
            if management != nil { moduleHost.panel.reload() }
            // 1.5.0：正常启动（无参数）且从未确认过「进入主界面」→ 只显示管理窗口；显式入口保持原行为。
            // 判定是 Foundation-only 的纯策略（Tests/ManagementEntry 覆盖）。
            let startInManagement = ManagementEntryPolicy.decide(ManagementEntryContext(
                options: options,
                hasEnteredMain: management?.hasEnteredMain ?? false,
                managementAvailable: management != nil)).startsInManagement
            // 进入影院的这一刻就浏览局域网，让「查找并连接到本地网络上的设备」马上出现。
            // --mock / 仅文件页不触发，避免测试和后台角色弹系统授权；「先管理」启动时推迟到用户
            // 确认进入主界面之后再探测（见 onMainEntered），别在只有管理窗口时先弹系统授权。
            if normalHome && options != ["--mock"] && !startInManagement {
                LocalNetworkLaunchProbe.start()
            }
            let browser: MTBrowserFactory?
            if let keyboard = pad {
                browser = { initialURL, onExit in
                    let config = try ConfigStore.cinemaClient(.browser)
                    return CinemaBrowserRoute.makePage(config: config, initialURL: initialURL, browserKeyboard: { initial, prompt, frame in
                        await keyboard.presentBrowser(initial: initial, prompt: prompt, mode: .text, onOcclusion: frame)
                    }, canvasKeyboard: { prompt, frame, onBackspace in
                        await keyboard.presentCanvas(prompt: prompt, onOcclusion: frame, onBackspace: onBackspace)
                    }, secureBrowserKeyboard: { _, prompt, frame in
                        await keyboard.presentBrowser(initial: "", prompt: prompt, mode: .text, secure: true, onOcclusion: frame)
                    }, library: moduleHost.library, importTorrent: { url in
                        try await downloadAdapter.addManagedTorrentFile(url)
                    }, onExit: onExit)
                }
            } else { browser = nil }
            let onUserClosedUI: (@MainActor () -> Void)?
            if options == ["--mock"] { onUserClosedUI = nil }
            else {
                onUserClosedUI = {
                    do { _ = try LaptopApplianceStore.standard.update { $0.userClosedUI() } }
                    catch { emit("笔记本家电策略：无法记录关闭次数。", to: .standardError) }
                }
            }
            let openManagement: (@MainActor () -> Void)?
            let openModuleFile: (@MainActor (URL) -> Void)?
            let showOnLaunch: (@MainActor () -> Void)?
            if let management {
                openManagement = management.show; openModuleFile = management.open
                if normalHome && !explicitWizard {
                    if startInManagement {
                        // 1.5.0：只显示管理窗口。即使旧 marker 已落地也要 show()——用户还没点过「进入主界面」。
                        // 不走 firstPresentation（那是「首次管理」语义，且 marker 已置位时会直接返回）。
                        // 影院窗口已由 runMock 创建但保持隐藏，等确认后由 goToCinemaHome 显示并等回执。
                        showOnLaunch = { management.show() }
                        // 1.4.0 的录屏/NAS 启动提示要挂在可见的影院窗口上；先管理时不能提前弹，
                        // 推迟到用户确认进入主界面、回执 homeReady 后再补做（每次进程一次）。
                        // 1.5.0.18：开发快照与正式版一致，不再跳过。
                        management.onMainEntered = { [weak management] in
                            LocalNetworkLaunchProbe.start()
                            guard let management else { return }
                            runFormalLaunchPrompts(management: management, showFirstManagement: false)
                        }
                    } else if DevelopmentChannel.enabled && recovering {
                        // 开发版 game companion 的恢复入口保留原行为：直接回影院首页，不弹首次管理。
                        showOnLaunch = {
                            Task { @MainActor in _ = await management.goToCinemaHome?(HomeReturnTiming()) }
                        }
                    } else {
                        // 1.4.0：窗口已在运行循环里；进入客户端即处理录屏授权——只弹应用内 Mac 样式提示，
                        // 不再调用 SCK/CGRequest 去拉 macOS 系统录屏审批框（用户验收反馈）；已授权时只记日志。
                        // 未授权时弹应用内提示并引导打开系统设置（不依赖手机连接，每次启动未授权都提示）。
                        // 1.5.0 把这段内联逻辑抽成 runFormalLaunchPrompts（行为不变，先管理时复用其补做）。
                        // 1.5.0.18：开发快照也走同一启动提示（屏幕录制引导 + NAS 网络卷确认 + 首次管理）。
                        showOnLaunch = { runFormalLaunchPrompts(management: management, showFirstManagement: true) }
                    }
                } else { showOnLaunch = nil }
            } else { openManagement = nil; openModuleFile = nil; showOnLaunch = nil }
            let configureWorkspace: @MainActor (T18ShellModel,T19ExitFlow) -> Void = { [weak management] model,flow in
                management?.alerts = model.alerts
                model.localFiles = localFileAccess
                WorkspaceHost.configure(model,flow)
                model.openManagement = openManagement
                model.openRemoteManagement = { [weak management] in management?.presentPhonePage() }
                // 1.3.1：设置 → 手机遥控页直接嵌入二维码卡片，并接上三行服务操作（与卡片共用同一模型）。
                wireRemoteSettingsCard(model, card: remoteCard)
                model.displayBackend = manualDisplay.backend; model.audioBackend = CinemaAppAudio.settingsBackend(); model.systemVolumeBackend = systemVolume
                // 1.5.0：设置 →「重启并回到管理菜单」。清掉「已进入主界面」标记，等本进程退出后
                // 重新 `open -n` 同一个 app bundle；再次正常启动就会重新走 managementOnly。
                model.requestRestartToManagement = { [weak model] in
                    let defaults = UserDefaults(suiteName: DevelopmentChannel.suite("MacTheater.Management")) ?? .standard
                    ManagementEntryPolicy.resetForManagementRestart(defaults)
                    defaults.synchronize()
                    let script = ManagementEntryPolicy.relaunchAfterExitScript(bundlePath: Bundle.main.bundleURL.path,
                                                                               pid: getpid())
                    let launcher = Process()
                    launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
                    launcher.arguments = ["-c", script]
                    launcher.standardInput = FileHandle.nullDevice
                    launcher.standardOutput = FileHandle.nullDevice
                    launcher.standardError = FileHandle.nullDevice
                    do { try launcher.run() } catch {
                        model?.hostNotice("无法启动重启程序：" + error.localizedDescription)
                        return
                    }
                    NSApp.terminate(nil)
                }
            }
            var homeVoiceStart: ((@escaping @MainActor (CinemaHomeVoiceState?) -> Void) -> Void)?
            var homeVoiceStop: (@MainActor () -> Void)?
            var homeVoiceCancel: (@MainActor () -> Void)?
            if let voiceController {
                homeVoiceStart = { update in voiceController.startHomeVoice(update: update) }
                homeVoiceStop = { voiceController.stopHomeVoice() }
                homeVoiceCancel = { voiceController.cancelHomeVoice() }
            }
            try ShellApp.runMock(targetDisplayID: autoDisplay, makeFilePage: { index in
                guard let root = roots[index] else { return nil }
                return try FilePageFactory.make(rootURI: root.uri, shareName: root.shareName)
            }, makeBrowser: browser, gameShelf: games?.library.shelf, automation: management?.ai?.shell,
               makeLocalFiles: { rootPath in try CinemaLocalFilePageFactory.make(access: localFileAccess, rootPath: rootPath) },
               makeDownloads: {
                   CinemaDownloadsPage(control: downloadAdapter, torrentAccess: localFileAccess,
                                        browserDirectory: seedDirectory)
               },
               localFileAccess: localFileAccess,
               makeServerRoot: { index in index == 0 ? nasHome?.makeServerPage() : nil },
               serverRootRequests: nasHome?.serverRootRequests, onNASSetupInContext: setupNAS, onNASActivate: activateNAS, onBackgroundNASReady: backgroundNAS, onHomeReady: homeReady,
               onUserClosedUI: onUserClosedUI, onCinemaWindowCreated: { window in
                    displayIO.window = window; remote?.configureWindow(window); games?.bind(window)
                    Task { @MainActor in await macRemoteMute.restoreInterruptedSnapshot() }
                },
               modulePanel: management == nil ? nil : moduleHost.panel, openManagement: openManagement,
               openManagementOverview: management?.overview, openModuleFile: openModuleFile,
               bindManagementHome: { [weak management] goHome in
                   games?.returnHome = goHome
                   management?.goToCinemaHome = goHome
                   management?.nas.returnToManagement = { [weak management] in management?.overview() }
                   // 1.5.0：NAS 面板的「关闭管理并进入影院主页」也走同一确认入口（不绕过确认弹窗）。
                   management?.nas.enterCinemaHome = { [weak management] in management?.requestEnterCinema() }
               },
               bindCinemaPhone: { [weak management] open in
                   management?.openCinemaPhone = open
               },
               onNormalLaunch: showOnLaunch,
               makePhonePage: { onBack in
                   if let remoteCard { return AnyView(CinemaPhonePage(card: remoteCard, onBack: onBack)) }
                   return AnyView(CinemaPhoneUnavailablePage(onBack: onBack))
               },
               homeVoiceStart: homeVoiceStart,
               homeVoiceStop: homeVoiceStop,
               homeVoiceCancel: homeVoiceCancel,
               onPlaybackActive: { active in
                    awake.setPlaybackActive(active); remote?.setPlaybackActive(active)
                    Task { @MainActor in
                        await macRemoteMute.restoreInterruptedSnapshot()
                        if active { try? await macRemoteMute.reconcile() }
                    }
                },
               onRemoteStreaming: { [weak remote] active in
                    remote?.setRemoteStreaming(active)
                },
               onImageBrowserChange: { [weak remote] _ in
                    Task { @MainActor in await remote?.broadcastState() }
                },
               // 1.3.6：路由变化（尤其打开/关闭内置浏览器）后补发 `/api/state`，手机据此自动
               // 切换触摸板/Xbox 手柄；1.3.8 起屏幕键盘打开/关闭也走同一广播（broadcastRemoteState）。
               onRemoteStateDirty: broadcastRemoteState,
               remoteImage: remoteImage,
               remoteBrowser: remoteBrowser,
               remotePage: remotePage,
               remoteKeyboard: remoteKeyboard,
               onStandby: awake.setStandby,
               foregroundRequests: HDMILidWatcher.foregroundRequests(initialDisplayID: autoDisplay),
               onHomeForegroundVisible: awake.setHomeVisible,
               onProjectionState: { state in
                   awake.setForegroundVisible(state.eligible)
                   projectionLog.record(state, held: awake.hasUnreleasedAssertion)
               }, onProjectedControllerInput: awake.controllerInteraction,
               observeLease: awake.observeSuccessfulActions, stopLease: awake.stop,
               leaseIsHeld: { awake.hasUnreleasedAssertion },
               configureWorkspace: configureWorkspace,
               firstLaunch:firstLaunch, showWizard:explicitWizard, startInManagement: startInManagement,
               externalInput:pad?.stream, alerts:pad?.alerts, systemVolumeHUD:volumeHUD,
                                  onInputFocus:{ pad?.focus($0) },
                                   remoteGestures: remoteGestures,
                                   remoteInput: remoteInputs.stream,
                                   remoteInputAvailability: remoteInputAvailability,
                                   onRemoteStateReady: { [weak remote, weak management] provider in
                                       remote?.stateProvider = provider
                                       management?.ai?.shell.setStateProvider(provider)
                                   },
                                   onRemoteWindowChange: { [weak remote] window in remote?.configureWindow(window) })
            break
        }
        throw LaunchFailure.usage
    default: throw LaunchFailure.usage
    }
} catch LaunchFailure.usage { emit("用法：MacTheater state … | --role ui|svc-nas|svc-library|svc-ops|probe [参数]", to: .standardError); exit(EX_USAGE) }
catch {
    // 诊断改进：把具体失败原因写到标准错误，而不是只给一行通用文案。
    emit("MacTheater：操作失败，未通过运行条件。详情：\(error.localizedDescription)", to: .standardError)
    exit(EXIT_FAILURE)
}

/// 1.5.0：正式通道的录屏/NAS 启动提示（从原 `showOnLaunch` 内联逻辑原样抽出，行为不变）。
/// 1.5.0.18：开发快照与正式版共用同一启动提示。
/// - Parameter showFirstManagement: true = 1.5.0 之前的正常启动（提示结束后 `firstPresentation()`）；
///   false = 「先管理窗口」确认进入后的补做（已进入，不再弹首次管理窗口）。
/// - Note: 必须在影院主窗口已可见/可作 sheet 宿主之后调用；「先管理」启动时由 `onMainEntered` 延后补做。
@MainActor private func runFormalLaunchPrompts(management: CinemaManagementWindow, showFirstManagement: Bool) {
    ScreenRecordingAccess.prepareAtLaunch()
    // 录屏提示以 sheet 挂在影院窗口时，先等它结束再继续启动后的模态提示/首次管理窗口：
    // NAS 网络卷确认会用 runModal，叠加会错乱。最多等 30 秒，用户一直不处理也不永久卡住启动；
    // 超时后照常继续后续启动流程。
    Task { @MainActor [weak management] in
        if ScreenRecordingAccess.isPromptActive {
            let deadline = ContinuousClock.now + .seconds(30)
            while ScreenRecordingAccess.isPromptActive, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        management?.nas.promptNetworkVolumeAccessOnLaunch()
        if showFirstManagement { management?.firstPresentation() }
    }
}

// MARK: - M09 输入 → M13 冻结协议桥（T16/T17 接线备件）
//
// M09Input target 只依赖 CoreKit/ContractKit，不能 import M13Shell；M13 的
// `MTInputSource`/`MTTextInputPresenting` 是 T09 冻结协议。两者只在 MTApp（依赖全部模块）汇合。
// 正式外壳注入由 M00/M13 接线时直接引用下面两个类型；本轮探针入口不依赖它们。

/// 手柄语义动作 → M13 `MTInputSource` 的即插即用桥。
private struct M09GamepadShellSource: MTInputSource {
    /// M09 手柄输入源；调用方负责 `start()`/`close()`。
    let source: GamepadInputSource

    /// 单播语义事件流；M09 动作逐个映射为 `MTInputEvent`。
    ///
    /// - Returns: 事件流；手柄断开重连期间保持存活，输入源关闭时结束。
    /// - Note: 复用 M09 输入源的单订阅语义；重复订阅得到空流。
    func events() -> AsyncStream<MTInputEvent> {
        let source = self.source
        return AsyncStream { continuation in
            let task = Task {
                for await action in source.actions() {
                    continuation.yield(Self.event(for: action))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// M09 语义动作 → M13 语义事件。
    ///
    /// - Parameter action: M09 输入语义动作。
    /// - Returns: 对应 `MTInputEvent`；两者语义一一对应，无文本/键盘通道。
    private static func event(for action: M09InputAction) -> MTInputEvent {
        switch action {
        case .move(let direction): return .move(Self.direction(direction))
        case .confirm: return .confirm
        case .back: return .back
        case .menu: return .menu
        case .playPause: return .playPause
        case .stop: return .stop
        case .seek(let deltaMs): return .seek(deltaMs: deltaMs)
        case .subtitle: return .subtitle
        case .audioTrack: return .audioTrack
        case .openSettings: return .openSettings
        case .volumeDelta(let delta): return .volumeDelta(delta)
        }
    }

    /// M09 方向 → M13 方向。
    private static func direction(_ direction: M09Direction) -> MTDirection {
        switch direction {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        }
    }
}

/// 屏幕键盘 → M13 `MTTextInputPresenting` 的即插即用桥。
///
/// - Note: M13 冻结协议只有 text/number 两档；密码/遮罩由 M13 `MTTextFieldState` 负责，
///   因此 `secure` 输入借 `.text` 通道（键盘明文只回给调用方，组件负责遮挡与日志安全）。
@MainActor
private final class M09KeyboardPresenterBridge: MTTextInputPresenting {
    private let presenter: ScreenKeyboardPresenter

    /// 包装 M09 屏幕键盘呈现器。
    init(presenter: ScreenKeyboardPresenter) {
        self.presenter = presenter
    }

    /// 打开屏幕键盘并等待一次提交。
    ///
    /// - Parameters:
    ///   - initial: 初始文本。
    ///   - prompt: 中文标题。
    ///   - mode: M13 输入模式；number 映射为数字键盘，其余为文本键盘。
    /// - Returns: 确认文本；取消返回 nil。
    /// - Note: 在主线程调用；关闭后由呈现器恢复原 first responder。
    func present(initial: String, prompt: String, mode: MTTextInputMode) async -> String? {
        let keyboardMode: M09TextMode = mode == .number ? .number : .text
        return await presenter.present(initial: initial, prompt: prompt, mode: keyboardMode)
    }
}
