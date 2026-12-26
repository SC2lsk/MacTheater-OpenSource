// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 文件: ScreenRecordingAccess.swift · 责任: 进入客户端即处理屏幕录制授权，并在抓屏失败时复用同一提示
import AppKit
import CoreGraphics
import CoreKit
import ScreenCaptureKit

/// 屏幕录制授权入口（1.3.7）。
///
/// 1.4.0（用户验收反馈）：启动时不再主动调用 ScreenCaptureKit / `CGRequestScreenCaptureAccess` 去拉
/// macOS 自己的录屏审批框；未授权时只显示应用内的 Mac 样式 sheet（「打开系统设置」/「稍后」）。
/// 用户点「打开系统设置」时再调用一次 `CGRequestScreenCaptureAccess()`：这是 macOS 把当前版本登记进
/// 「录屏与系统录音」列表（并弹出一次系统确认）的唯一入口，登记后用户直接打开开关即可，无需手动 + 找 App。
/// 抓屏失败时 `guide()` 复用同一套应用内提示，并做 15 秒节流避免与启动提示叠加。
@MainActor
enum ScreenRecordingAccess {
    /// macOS 13+ opens this pane directly. The legacy anchor is only a fallback.
    static let preferencesURL = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")!
    private static let fallbackURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    /// 启动提示与抓屏失败提示之间的最小间隔：避免同一次故障/启动在短时间内叠弹多个提示。
    static let promptThrottleSeconds: TimeInterval = 15

    /// 最近一次主动提示（应用内弹窗）的单调时间；每次进程启动从 0 开始。
    private static var lastPromptUptime: TimeInterval = 0
    /// 应用内未授权弹窗是否正在显示（sheet / runModal 未结束），防止重入叠弹。
    private static var alertVisible = false
    /// 应用内未授权提示是否仍在进行（1.4.0 起不再有系统审批请求，故只看应用内 sheet）。
    /// 启动流程据此把 NAS 网络卷确认/首次管理窗口等其它模态提示延后，避免与 sheet 叠加。
    static var isPromptActive: Bool { alertVisible }

    static var isAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    /// Opens the Screen Recording pane whenever the user asks from the management window.
    static func openSettings() {
        guard NSApplication.shared.isRunning else { return }
        // 1.4.0：仅当用户点「打开系统设置」时才请求一次，让 macOS 把本版本登记进录屏列表（用户无需手动 + 找 App）。
        // 启动时不调用；因此启动阶段只出现应用内 Mac 样式小窗。
        // 1.5.0.33：TCC 对 `com.mactheater.cinema.development` 会按 bundle id 经 LaunchServices
        // 解析应用路径/显示名（实测 12:05:52 解析到旧 1.5.0.1，系统设置列表因此出现「1.5.0.1」）。
        // 在申请授权/打开设置之前先同步清一遍旧 LS 登记，确保 TCC 解析到当前版本。
        _ = LaunchServicesMaintenance.cleanNow(reason: "before-screen-recording-settings")
        _ = CGRequestScreenCaptureAccess()
        _ = NSWorkspace.shared.open(preferencesURL) || NSWorkspace.shared.open(fallbackURL)
        // 打开录屏列表本身会触发 siriactionsd/Spotlight 重新登记旧的 1.5.0.1（13:02/13:03 实测）；
        // 在随后的短窗口内再清两次（后台、静默），让列表里的名字回到当前版本。
        for delay in [1.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                LaunchServicesMaintenance.recheckInBackground(reason: "after-screen-recording-settings")
            }
        }
    }

    /// 进入客户端（正常启动、影院窗口已出现且运行循环已转起来）时调用。
    ///
    /// 1.4.0（用户验收反馈）：这里**不再**调用 `SCShareableContent.current` / `CGRequestScreenCaptureAccess`，
    /// 因而启动时不会弹 macOS 系统录屏审批框（`universalAccessAuthWarn`）；只保留应用内 Mac 样式半透明 sheet：
    /// 未授权 → 弹出「MacTheater 需要屏幕录制权限」；已授权 → 只记录日志，保持安静。
    /// 用户点 sheet 的「打开系统设置」时由 `openSettings()` 登记当前版本并打开设置；若应用被强制保活导致
    /// 无法退出授权，先暂停保活、开启后再恢复。
    /// - Note: 必须在运行循环/窗口出现之后调用（1.3.4 教训：启动前访问 AppKit 会 trap）；不阻塞启动/手机服务。
    static func prepareAtLaunch() {
        guard NSApplication.shared.isRunning else { return }
        lastPromptUptime = ProcessInfo.processInfo.systemUptime
        if isAuthorized {
            MTLog.info("privacy.screenRecording.prompt", ["authorized": "true", "source": "launch"])
        } else {
            presentUnauthorizedAlert(source: "launch")
        }
    }

    /// 抓屏失败（`onScreenRecordingNeeded`）时调用：复用应用内未授权提示，15 秒节流。
    ///
    /// 1.4.0：不再触发系统录屏审批框；已授权时只记日志（抓屏失败由远程服务自身状态提示），未授权则弹应用内 sheet。
    static func guide() {
        guard NSApplication.shared.isRunning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPromptUptime >= promptThrottleSeconds else { return }
        lastPromptUptime = now
        if isAuthorized {
            MTLog.info("privacy.screenRecording.prompt", ["authorized": "true", "source": "captureFailure"])
        } else {
            presentUnauthorizedAlert(source: "captureFailure")
        }
    }

    /// 未授权时的应用内提示：窗口可挂 sheet 则 `beginSheetModal(for:)`，否则 `runModal()`。
    /// 默认按钮「打开系统设置」→ `openSettings()`；「稍后」只关闭提示。
    private static func presentUnauthorizedAlert(source: String) {
        guard NSApplication.shared.isRunning, !alertVisible else { return }
        alertVisible = true
        MTLog.info("privacy.screenRecording.prompt", ["authorized": "false", "source": source])
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "MacTheater 需要屏幕录制权限"
        alert.informativeText = """
        未授权时，手机连接后看不到影院画面，也无法抓屏。
        点下方「打开系统设置」：macOS 会把 MacTheater 加入「录屏与系统录音（旧版叫屏幕录制）」列表，随后在列表里打开它即可（无需手动找 App 添加）；授权后可能需要重新打开应用。
        若应用被强制保活/常驻导致无法退出授权，请先暂停保活，授权后再恢复。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if let host = alertHostWindow() {
            alert.beginSheetModal(for: host) { response in
                Task { @MainActor in
                    alertVisible = false
                    if response == .alertFirstButtonReturn {
                        openSettings()
                    } else {
                        // 「稍后」：启动提示已结束，不占用 15s 节流窗口——随后抓屏失败时 guide() 仍应提示一次
                        //（CinemaRemoteService 每次启动只请求一次 guide，被节流吞掉就不会再提醒）。
                        lastPromptUptime = 0
                    }
                }
            }
        } else {
            let response = alert.runModal()
            alertVisible = false
            if response == .alertFirstButtonReturn {
                openSettings()
            } else {
                // 「稍后」：同上，释放节流窗口，让随后的抓屏失败提示能出现。
                lastPromptUptime = 0
            }
        }
    }

    /// 能挂 sheet 的宿主窗口：优先当前 key/main 窗口；面板、已挂 sheet、最小化、不可见窗口不挂。
    private static func alertHostWindow() -> NSWindow? {
        guard NSApp.modalWindow == nil else { return nil }
        for candidate in [NSApp.keyWindow, NSApp.mainWindow] {
            guard let window = candidate, window.isVisible, !window.isMiniaturized,
                  window.attachedSheet == nil, window.sheetParent == nil,
                  !(window is NSPanel) else { continue }
            return window
        }
        return nil
    }
}
