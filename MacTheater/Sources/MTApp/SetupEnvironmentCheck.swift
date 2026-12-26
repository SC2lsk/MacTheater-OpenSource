// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 文件: SetupEnvironmentCheck.swift · 责任: 1.5.0「测试设置环境」按钮的环境自检
//
// 在用户点「进入主界面」之前，把之后会用到的权限/配置一次试个遍并弹窗说清楚还缺什么：
//   - 系统权限（1.5.0.18 补齐）：屏幕录制（真抓一帧）、麦克风录音、辅助功能（操作电脑）、输入监控
//     —— 用户点「测试设置环境」时，对尚未决定/尚未请求过的项各发一次系统授权提示；
//        已拒绝的不再反复请求，直接给系统设置深链与可读指引（不代用户点系统弹窗）。
//   - HTTPS 证书：是否已有自签名或已配置的 TLS 身份
//   - 手机遥控服务：是否在运行
//   - NAS 三级文件夹：对已授权 NAS 根只读扫描最多三级文件夹名（NAS 未连接/未授权会报错）
//   - 本地网络：Bonjour 浏览是否就绪
//   - 本地文件授权：已授权位置数量（可选，但本地文件/BT 整理需要）
// 权限清单/状态→文案/是否请求的纯策略在 SetupPermissionRequests.swift。
// 只读/只探测：不改设置、不挂载、不替用户点系统授权；请求 API 只在这个按钮入口调用
// （启动时的屏幕录制引导仍走 ScreenRecordingAccess，不会因为启动而弹一堆权限）。
// 时间有限（NAS 20s、本地网络 2s、抓屏 8s）。
import AppKit
@preconcurrency import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import Network
import ScreenCaptureKit
import M13Shell

private enum ScreenProbeError: Error { case unavailable }

/// One JPEG frame from ScreenCaptureKit, on whatever thread calls it. Kept off the main actor
/// because this API can block its caller until the system finishes (or never finishes) a capture.
private func probeScreenshotJPEG(screenID: UInt32?) async throws -> Data {
    let content: SCShareableContent
    do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
    catch { throw ScreenProbeError.unavailable }
    // 1.5.0.33：与 AI screenshotJPEG 同样的修复——NSScreen.frame 与 SCDisplay.frame 坐标系不同
    // （外接屏 AppKit y=-199 vs SC y=0），不能按 frame 相等比较；按 displayID 匹配。
    let wanted = screenID ?? CGMainDisplayID()
    let display = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays.first
    guard let display else { throw ScreenProbeError.unavailable }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let config = SCStreamConfiguration()
    config.width = min(display.width, 3840)
    config.height = min(display.height, 2160)
    config.showsCursor = true
    let image: CGImage
    do { image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
    catch { throw ScreenProbeError.unavailable }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else {
        throw ScreenProbeError.unavailable
    }
    return data
}

@MainActor enum SetupEnvironmentCheck {
    struct Item: Sendable {
        let ok: Bool
        let title: String
        let detail: String
        /// 仅系统权限项有值：结果弹窗的「打开系统设置…」选择器按它列缺失面板。
        var permission: SetupPermissionKind?

        init(ok: Bool, title: String, detail: String, permission: SetupPermissionKind? = nil) {
            self.ok = ok
            self.title = title
            self.detail = detail
            self.permission = permission
        }
    }

    /// 本进程里已经为用户发起过系统授权提示的权限（只在内存里，重启 App 后清零）。
    /// 用途：同一权限不反复弹窗 —— 已请求过仍未授权时，再点自检直接给系统设置指引。
    private static var requestedKinds: Set<SetupPermissionKind> = []

    /// 单个系统权限请求最多等用户响应多久（秒）。
    /// 某个系统弹窗无人处理时不能让「测试设置环境」永久卡住：等这么久后不再发新的权限请求，
    /// 直接完成其余检查并按尚未授权给出指引（用户处理完弹窗后可再点一次复核）。无任何定时循环重试。
    private static let permissionRequestTimeoutSeconds: Double = 60

    static func run(for host: CinemaManagementWindow,
                    progress: @MainActor (String) -> Void = { _ in }) async -> [Item] {
        var items: [Item] = []

        // 0. 系统权限：先只读现状，再对「尚未决定 / 本进程尚未请求过」的项各发一次系统授权提示。
        //    只有用户点「测试设置环境」才会走到这里（启动路径不调用这些请求 API）。
        //    系统提示出现后等用户自行允许；不替用户点、不在回调/定时器里循环催。
        progress("正在检查系统权限…")
        var states = SetupPermissionProbe.allStates()

        // 请求顺序固定为 SetupPermissionPolicy.requestOrder：麦克风（系统框里直接允许/拒绝）→
        // 辅助功能提示 → 输入监控 → 屏幕录制登记（最后，会打开系统设置）。
        // 已授权、已拒绝/被限制、本进程已请求过的一律不在 plan 里（不重复 requestAccess / 不反复弹窗）。
        let plan = SetupPermissionPolicy.requestPlan(states: states, alreadyRequested: requestedKinds)
        for kind in plan {
            progress(kind.requestProgressText)
            requestedKinds.insert(kind)
            // 异步/阻塞类请求都套一个等待上限：系统弹窗没人点时不永久卡住自检；
            // 超时只是不再等（请求若稍后被允许，下次自检会重新读到已授权）。
            var requestTimedOut = false
            switch kind {
            case .microphone:
                do {
                    _ = try await Self.within(seconds: permissionRequestTimeoutSeconds) {
                        await SetupPermissionProbe.requestMicrophone()
                    }
                } catch { requestTimedOut = true }
            case .accessibility:
                // AX 的提示按文档是异步弹出的，会立即返回；必须在主线程调用（当前就在 MainActor）。
                _ = SetupPermissionProbe.promptAccessibility()
            case .inputMonitoring:
                do {
                    _ = try await Self.within(seconds: permissionRequestTimeoutSeconds) {
                        await SetupPermissionProbe.requestInputMonitoring()
                    }
                } catch { requestTimedOut = true }
            case .screenRecording:
                do {
                    _ = try await Self.within(seconds: permissionRequestTimeoutSeconds) {
                        await SetupPermissionProbe.requestScreenRecording()
                    }
                } catch { requestTimedOut = true }
            }
            // 回调可能在后台线程/同步 API 返回；await 之后这里已回到 MainActor，再读一次状态。
            states[kind] = SetupPermissionProbe.state(for: kind)
            if states[kind] == .authorized { requestedKinds.remove(kind) }
            if requestTimedOut {
                // 还有系统弹窗在等用户处理：不要再叠新的系统提示，先完成其它检查并展示结果。
                progress("\(kind.title)的授权提示仍在等待；先完成其余检查，之后可再点「测试设置环境」复核…")
                break
            }
            progress(kind.requestReturnedProgressText)
        }

        // 1. 屏幕录制：在后台线程真的抓一帧。抓屏 API 会占住调用线程；放在主线程上时，
        // 8 秒超时到了也画不出结果窗口。超时后不再等这一帧，照样弹出检查结果。
        progress("正在验证屏幕录制（最多 8 秒）…")
        let screenState = states[.screenRecording] ?? .notGranted
        var screenOK = false
        var screenDetail: String
        if host.ai?.shell != nil {
            let screenID = ScreenCaptureDisplayPicker.displayID(of: host.hostWindow?.screen ?? NSScreen.main)
            do {
                let data = try await Self.within(seconds: 8) { try await probeScreenshotJPEG(screenID: screenID) }
                screenOK = !data.isEmpty
                screenDetail = screenOK ? "实际抓屏成功（JPEG \(max(1, data.count / 1024)) KB）" : "抓屏返回空数据"
            } catch is CheckTimeout {
                screenDetail = "抓屏超过 8 秒没有结果。请到 系统设置 → 隐私与安全性 → 屏幕录制 打开 MacTheater 后重试。"
            } catch {
                screenDetail = "抓屏失败。请到 系统设置 → 隐私与安全性 → 屏幕录制 打开 MacTheater 后重试。"
            }
        } else {
            screenOK = screenState == .authorized
            screenDetail = screenOK ? "已授权（未实际抓屏）" : ""
        }
        if screenOK {
            // 真实抓屏成功：保留原来的成功文案（「实际抓屏成功（JPEG N KB）」/「已授权（未实际抓屏）」）。
            items.append(Item(ok: true, title: SetupPermissionKind.screenRecording.title,
                              detail: screenDetail, permission: .screenRecording))
        } else if screenState == .authorized {
            // 权限开关已开，但这次真实抓屏失败/超时：保留原抓屏失败提示（不是系统权限没开）。
            items.append(Item(ok: false, title: SetupPermissionKind.screenRecording.title,
                              detail: screenDetail, permission: .screenRecording))
        } else {
            let mapped = SetupPermissionPolicy.item(for: .screenRecording, state: screenState,
                                                    alreadyRequested: requestedKinds.contains(.screenRecording))
            items.append(Item(ok: mapped.ok, title: mapped.title, detail: mapped.detail, permission: .screenRecording))
        }

        // 2. 麦克风录音、辅助功能（操作电脑）、输入监控：纯策略把状态映射为 ✅/⚠️ 与可读指引。
        for kind in [SetupPermissionKind.microphone, .accessibility, .inputMonitoring] {
            let mapped = SetupPermissionPolicy.item(for: kind,
                                                    state: states[kind] ?? .notGranted,
                                                    alreadyRequested: requestedKinds.contains(kind))
            items.append(Item(ok: mapped.ok, title: mapped.title, detail: mapped.detail, permission: kind))
        }

        // 3. HTTPS 证书。
        var certOK = false
        var certDetail: String
        if let remote = host.remote {
            if !remote.requiresTLS {
                certOK = true
                certDetail = "未勾选 HTTPS 证书，手机遥控走内网明文。"
            } else {
                certOK = remote.isSecure && (remote.secureHost?.isEmpty == false)
                certDetail = certOK ? "HTTPS 已就绪 · \(remote.secureHost ?? "")。证书存在本机文件里，不使用钥匙串。"
                    : "已勾选 HTTPS，但还没有证书：到「手机遥控」页生成证书后再开启。"
            }
        } else {
            certDetail = "手机遥控服务未装配"
        }
        items.append(.init(ok: certOK, title: "HTTPS 证书", detail: certDetail))

        // 4. 手机遥控服务。
        let serviceOK = host.remote?.isRunning == true
        items.append(.init(ok: serviceOK, title: "手机遥控服务",
                           detail: serviceOK ? "运行中 · 端口 \(host.remote?.port ?? 0)"
                               : "未运行：到「手机遥控」页开启（进入该页也会自动开启）"))

        // 5. NAS 三级文件夹名（只读扫描；需要已连接 NAS 并授权目录）。
        //    1.5.0.18 起开发（测试）版也可访问 NAS，不再加「开发版不访问 NAS」的禁用前缀。
        let scan = await host.nas.environmentFolderScan(maxDepth: 3)
        if let error = scan.error {
            items.append(.init(ok: false, title: "NAS 三级文件夹", detail: error))
        } else {
            let preview = scan.names.prefix(8).joined(separator: "、")
            let tail = scan.names.count > 8 ? "…" : ""
            let list = scan.names.isEmpty ? "（没有子文件夹）" : "：" + preview + tail
            let cut = scan.truncated ? "（已截断）" : ""
            items.append(.init(ok: true, title: "NAS 三级文件夹",
                               detail: "扫到 \(scan.roots) 个授权根、\(scan.names.count) 个文件夹名\(cut)\(list)"))
        }

        // 6. 本地网络（Bonjour 浏览是否就绪；2 秒超时）。
        progress("正在探测本地网络（最多 2 秒）…")
        let localNetwork = await localNetworkReady()
        let localDetail: String
        switch localNetwork {
        case .some(true): localDetail = "Bonjour 浏览就绪"
        case .some(false): localDetail = "本地网络未授权或被拒：系统设置 → 隐私与安全性 → 本地网络 打开 MacTheater"
        case .none: localDetail = "2 秒内未确认；如手机连不上，到 系统设置 → 隐私与安全性 → 本地网络 检查 MacTheater"
        }
        items.append(.init(ok: localNetwork == true, title: "本地网络", detail: localDetail))

        // 7. 本地文件授权（可选，但本地文件/BT 整理要用）。
        let grants = host.localFiles?.grants ?? []
        items.append(.init(ok: !grants.isEmpty, title: "本地文件授权",
                           detail: grants.isEmpty ? "未授权本地文件：到「本地文件授权」添加（可选，本地文件/BT 整理需要）"
                               : "已授权 \(grants.count) 处"))

        return items
    }

    /// 弹窗列出每项 ✅/⚠️ 与具体说明；有未就绪项时明确告诉用户还缺什么。
    /// 缺系统权限时追加「打开系统设置…」按钮（按缺失项逐个打开对应 pane），不代用户点任何系统授权。
    static func present(_ items: [Item], host: CinemaManagementWindow) {
        let bad = items.filter { !$0.ok }
        let missingPermissions = bad.compactMap(\.permission)
        let alert = NSAlert()
        alert.alertStyle = bad.isEmpty ? .informational : .warning
        alert.messageText = bad.isEmpty ? "设置环境已就绪" : "还有 \(bad.count) 项未就绪"
        let lines = items.map { ($0.ok ? "✅ " : "⚠️ ") + $0.title + "：" + $0.detail }
        var text = lines.joined(separator: "\n")
        if bad.isEmpty {
            text += "\n\n所有权限/配置已通过，可以进入主界面。"
        } else {
            if !missingPermissions.isEmpty {
                text += "\n\n" + SetupPermissionPolicy.completionGuidance(for: missingPermissions)
            }
            text += "\n\n请先按上面的提示补全；未就绪项进入主界面后仍会影响对应功能。"
        }
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        if !missingPermissions.isEmpty {
            alert.addButton(withTitle: "打开系统设置…")
            // NSAlert 默认把第二个按钮当 Esc 的「取消」；这里第二个是打开设置，
            // 清掉 Esc 映射，避免用户按 Esc 关结果窗时误触打开设置（设置选择器里「取消」才管 Esc）。
            alert.buttons[1].keyEquivalent = ""
        }
        // 用应用级模态，保证点完一定看见结果。挂在 SwiftUI 窗口上的 sheet 可能不出现。
        NSApp.activate(ignoringOtherApps: true)
        host.hostWindow?.makeKeyAndOrderFront(nil)
        let response = alert.runModal()
        if !missingPermissions.isEmpty, response == .alertSecondButtonReturn {
            presentPermissionSettingsChooser(missingPermissions, host: host)
        }
    }

    /// 「打开系统设置…」：只缺一项时直接打开对应面板；缺多项时弹一个选择器，每个缺失面板一个按钮。
    private static func presentPermissionSettingsChooser(_ kinds: [SetupPermissionKind], host: CinemaManagementWindow) {
        guard !kinds.isEmpty else { return }
        if kinds.count == 1 {
            openPermissionSettings(kinds[0])
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "打开系统权限设置"
        alert.informativeText = "剩余 \(kinds.count) 项系统权限未就绪。请选择要打开的面板：\n"
            + "在列表里打开 MacTheater 的开关（若列表里没有 MacTheater，点列表下方「+」添加本应用）；"
            + "全部开好后回到本窗口，再点「测试设置环境」复核。"
        for kind in kinds { alert.addButton(withTitle: kind.settingsButtonTitle) }
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        host.hostWindow?.makeKeyAndOrderFront(nil)
        let response = alert.runModal()
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard index >= 0, index < kinds.count else { return }
        openPermissionSettings(kinds[index])
    }

    /// 打开某项权限对应的系统设置面板：先用 macOS 13+ 的 Privacy & Security 扩展深链，失败再退回旧深链。
    static func openPermissionSettings(_ kind: SetupPermissionKind) {
        for url in kind.settingsURLs {
            if NSWorkspace.shared.open(url) { return }
        }
    }

    private struct CheckTimeout: Error {}

    /// Resumes exactly once. A stuck screen capture must not keep the result dialog waiting:
    /// `withThrowingTaskGroup` still joins a cancelled child, so a capture that never returns
    /// would skip the alert even after the timeout fired.
    private final class FirstFinish<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<T, Error>, Never>?

        func begin(_ continuation: CheckedContinuation<Result<T, Error>, Never>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        func finish(_ result: Result<T, Error>) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: result)
        }
    }

    /// Starts `operation` off the main actor and returns when it finishes or when `seconds`
    /// elapse, whichever is first. A capture that never returns is left running; this function
    /// does not wait for it, so the result dialog can still be shown.
    private static func within<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let gate = FirstFinish<T>()
        let result: Result<T, Error> = await withCheckedContinuation { continuation in
            gate.begin(continuation)
            Task.detached {
                do { gate.finish(.success(try await operation())) }
                catch { gate.finish(.failure(error)) }
            }
            Task.detached {
                try? await Task.sleep(for: .seconds(seconds))
                gate.finish(.failure(CheckTimeout()))
            }
        }
        return try result.get()
    }

    private final class LocalNetworkProbe: @unchecked Sendable {
        private let continuation: CheckedContinuation<Bool?, Never>
        private let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: "local."), using: .tcp)
        private let lock = NSLock()
        private var done = false

        init(continuation: CheckedContinuation<Bool?, Never>) { self.continuation = continuation }

        func start() {
            // Retain the probe until the browser or the 2-second fallback settles the
            // continuation. With only weak captures the freshly created probe deallocates as
            // soon as `withCheckedContinuation`'s setup closure returns, and the continuation
            // is never resumed (self-check stays on "正在检测…" forever).
            browser.stateUpdateHandler = { state in
                switch state {
                case .ready: self.finish(true)
                case .failed, .waiting: self.finish(false)
                default: break
                }
            }
            browser.browseResultsChangedHandler = { _, _ in }
            browser.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                self.finish(nil)
            }
        }

        private func finish(_ value: Bool?) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            lock.unlock()
            // Break the browser→handler→probe retain cycle before resuming the waiting task.
            browser.stateUpdateHandler = nil
            browser.browseResultsChangedHandler = nil
            browser.cancel()
            continuation.resume(returning: value)
        }
    }

    /// 只做一次 Bonjour 浏览来确认本地网络权限是否已生效；不记录设备名/地址。
    private static func localNetworkReady() async -> Bool? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
            let probe = LocalNetworkProbe(continuation: continuation)
            probe.start()
        }
    }
}

/// 系统权限的只读探测与一次系统授权请求。只在用户点「测试设置环境」后由 SetupEnvironmentCheck 调用；
/// 纯决策（是否该请求、状态→文案、深链）在 SetupPermissionRequests.swift。
/// 所有请求都只发起一次、由用户在系统弹窗里自行允许/拒绝；本类不代点、不轮询、不循环弹窗。
@MainActor
private enum SetupPermissionProbe {
    /// 只读探测，不触发任何系统提示。
    static func state(for kind: SetupPermissionKind) -> SetupPermissionState {
        switch kind {
        case .screenRecording:
            return CGPreflightScreenCaptureAccess() ? .authorized : .notGranted
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .authorized
            case .notDetermined: return .notDetermined
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .denied
            }
        case .accessibility:
            return AXIsProcessTrusted() ? .authorized : .notGranted
        case .inputMonitoring:
            return CGPreflightListenEventAccess() ? .authorized : .notGranted
        }
    }

    static func allStates() -> [SetupPermissionKind: SetupPermissionState] {
        var result: [SetupPermissionKind: SetupPermissionState] = [:]
        for kind in SetupPermissionKind.allCases { result[kind] = state(for: kind) }
        return result
    }

    /// 麦克风：仅 notDetermined 时由调用方请求；系统框里用户选「允许/不允许」。
    /// 回调在任意后台队列，`withCheckedContinuation` 让 await 后回到 MainActor 再更新状态/进度。
    static func requestMicrophone() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    /// 辅助功能（操作电脑）：`kAXTrustedCheckOptionPrompt` 的提示是异步弹出的，需在主线程调用才会
    /// 挂到本应用；它只负责弹系统提示并登记，是否打开仍由用户在系统设置里自行决定。
    static func promptAccessibility() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 输入监控：弹系统提示并把本应用登记进「输入监控」列表。同步 C API，放后台线程避免卡住 UI。
    static func requestInputMonitoring() async -> Bool {
        await offMain { CGRequestListenEventAccess() }
    }

    /// 屏幕录制：把当前应用版本登记到「录屏与系统录音」列表（会弹一次系统提示）。
    /// 同步 C API，放后台线程，避免等用户操作时主线程 UI 卡住。
    static func requestScreenRecording() async -> Bool {
        await offMain { CGRequestScreenCaptureAccess() }
    }

    /// 在全局并发队列上执行同步 C API，并用 continuation 等出结果；MainActor 调用方只 await。
    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }
}

/// 自检进度浮窗：管理窗口按钮只显示「正在检测…」，而权限请求要等用户在系统弹窗里自行操作。
/// 用不抢焦点、不接收鼠标事件的小浮层显示当前步骤（如「正在请求麦克风…」）。
/// 系统授权弹窗由系统显示，这里不代点、也不阻塞系统弹窗。
@MainActor
private final class SetupCheckProgressHUD {
    private let panel: NSPanel
    private let label: NSTextField

    init(title: String, hostWindow: NSWindow?) {
        let width: CGFloat = 380
        let height: CGFloat = 56
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none

        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.wantsLayer = true
        container.layer?.cornerRadius = 12
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.separatorColor.cgColor

        let label = NSTextField(labelWithString: title)
        label.frame = NSRect(x: 16, y: 15, width: width - 32, height: 26)
        label.alignment = .center
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 2
        container.addSubview(label)
        panel.contentView = container

        if let hostWindow, hostWindow.isVisible {
            let frame = hostWindow.frame
            panel.setFrameOrigin(NSPoint(x: frame.midX - width / 2, y: frame.midY - height / 2))
        } else {
            panel.center()
        }
        self.panel = panel
        self.label = label
    }

    func show() { panel.orderFrontRegardless() }
    func update(_ text: String) { label.stringValue = text }
    func close() { panel.orderOut(nil) }
}

extension CinemaManagementWindow {
    /// 「设置环境自检」按钮入口：在后台检测，完成后在管理窗口上弹窗。
    /// 权限请求只在这个用户点击入口触发；启动时的屏幕录制引导仍走 ScreenRecordingAccess。
    func runSetupEnvironmentCheck() {
        guard !environmentCheckRunning else { return }
        environmentCheckRunning = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let hud = SetupCheckProgressHUD(title: "正在检查设置环境…", hostWindow: self.hostWindow)
            hud.show()
            let items = await SetupEnvironmentCheck.run(for: self) { text in hud.update(text) }
            hud.update("正在汇总检查结果…")
            hud.close()
            self.environmentCheckRunning = false
            SetupEnvironmentCheck.present(items, host: self)
        }
    }
}
