// SPDX-License-Identifier: GPL-3.0-or-later
// 常驻后台与开机启动：由管理窗口显式开启，安装器不静默注册。
import AppKit
import CoreKit
import Foundation

/// Owns the four user LaunchAgents that keep the appliance alive after the cinema window
/// closes and bring it back at login. Every state change is explicit and reversible from
/// the management window; nothing is registered by the installer or at app launch.
@MainActor
final class BackgroundRunController: ObservableObject {
    enum State: Equatable {
        case disabled, enabled, partial(Int), failed(String)
    }
    struct Service {
        let label: String, module: String, role: String?, watcher: Bool
        init(label:String, module:String, role:String?, watcher:Bool = false) {
            self.label=label; self.module=module; self.role=role; self.watcher=watcher
        }
    }
    /// 1.5.0.18：开发快照也可常驻后台，但 label 必须带开发 bundle id 前缀（如
    /// `com.mactheater.cinema.development.svc-nas`），绝不覆盖正式 1.4.0 的 `com.mactheater.*`。
    static var services: [Service] {
        [
        Service(label:DevelopmentChannel.backgroundAgentLabel("ui"), module:"M13", role:nil),
        Service(label:DevelopmentChannel.backgroundAgentLabel("svc-nas"), module:"M05", role:"svc-nas"),
        Service(label:DevelopmentChannel.backgroundAgentLabel("svc-library"), module:"M06", role:"svc-library"),
        Service(label:DevelopmentChannel.backgroundAgentLabel("svc-ops"), module:"M14", role:"svc-ops"),
        // HDMI/DP 出现时唤醒影院；这是“唤醒”能工作的前提。
        Service(label:DevelopmentChannel.backgroundAgentLabel("hdmi-lid"), module:"M02", role:"hdmi-lid-watch", watcher:true),
        ]
    }

    @Published private(set) var state: State = .disabled
    @Published private(set) var busy = false
    private let fileManager = FileManager.default
    private var support: URL { MTConfigPath.fileURL.deletingLastPathComponent() }
    private var agents: URL { fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory:true) }
    /// 开发快照的后台日志也走独立目录（`~/Library/Logs/MacTheater-Development`），不写正式日志目录。
    private var logs: URL { DevelopmentChannel.backgroundLogsDirectory() }
    private var executable: URL {
        Bundle.main.executableURL ?? URL(fileURLWithPath:CommandLine.arguments.first ?? "").standardizedFileURL
    }
    private var loaded: [String:Bool] = [:]

    var isEnabled: Bool { if case .enabled = state { return true }; return false }
    var title: String { isEnabled ? "已启用" : state == .disabled ? "未启用" : "部分启用" }
    var detail: String {
        let isolation = DevelopmentChannel.enabled ? " 开发版使用独立后台标签（MacTheater-Development）与 488xx 端口，不影响正式版服务。" : ""
        return switch state {
        case .enabled: "4 个后台服务正在运行（NAS、媒体库、运维、HDMI 唤醒）；关掉影院后继续待命，登录 Mac 自动启动影院。" + isolation
        case .disabled: "开启后：影院关掉也不断开 NAS，登录 Mac 自动回到影院；随时可在这里关闭。" + isolation
        case .partial(let count): "已就绪 \(count)/5 项（4 个后台服务 + 开机启动），建议重新开启一次以补齐。" + isolation
        case .failed(let message): "操作未完成：\(message)"
        }
    }

    init() { refresh() }

    func refresh() {
        var ready = 0
        for service in Self.services {
            let loadedNow = launchctlStatus(["print", "gui/\(getuid())/\(service.label)"]) == 0
            loaded[service.label] = loadedNow
            if service.role == nil {
                // 开机启动只要求登录项已登记；当前会话不重复拉起第二个影院窗口。
                if fileManager.fileExists(atPath: plistURL(service).path) { ready += 1 }
            } else if loadedNow { ready += 1 }
        }
        if ready == 0 { state = .disabled }
        else if ready == Self.services.count { state = .enabled }
        else { state = .partial(ready) }
    }

    func toggle() {
        guard !busy else { return }
        busy = true
        let enabling = !isEnabled
        Task { @MainActor in
            defer { busy = false }
            do {
                if enabling { try enableAll() } else { try disableAll() }
            } catch {
                state = .failed(error.localizedDescription)
                return
            }
            refresh()
        }
    }

    private func enableAll() throws {
        try prepareDirectories()
        for service in Self.services {
            let url = plistURL(service)
            try write(plist(service), to:url)
            // 开机启动项只登记，不在本会话立刻再启动一个影院；后台服务则立即启动。
            guard service.role != nil else { continue }
            // Re-register so a moved app or a stale job always points at this executable.
            _ = launchctlStatus(["bootout", "gui/\(getuid())/\(service.label)"])
            let status = launchctlStatus(["bootstrap", "gui/\(getuid())", url.path])
            guard status == 0 || launchctlStatus(["print", "gui/\(getuid())/\(service.label)"]) == 0 else {
                throw BackgroundRunError.bootstrap(service.label, status)
            }
        }
    }

    private func disableAll() throws {
        for service in Self.services {
            // 关掉开机启动只移除登录项；当前正在运行的影院窗口保持不动。
            if service.role != nil { _ = launchctlStatus(["bootout", "gui/\(getuid())/\(service.label)"]) }
            let url = plistURL(service)
            if fileManager.fileExists(atPath:url.path) { try fileManager.removeItem(at:url) }
        }
    }

    private func prepareDirectories() throws {
        for directory in [agents, logs, support] {
            try fileManager.createDirectory(at:directory, withIntermediateDirectories:true)
        }
        let session = support.appendingPathComponent("session.state")
        if !fileManager.fileExists(atPath:session.path) {
            try Data("running\n".utf8).write(to:session, options:.atomic)
        }
    }

    private func plistURL(_ service: Service) -> URL { agents.appendingPathComponent(service.label + ".plist") }

    private func plist(_ service: Service) -> [String:Any] {
        var arguments = [executable.path]
        if let role = service.role { arguments += ["--role", role] }
        var spec: [String:Any] = [
            "Label": service.label,
            "ProgramArguments": arguments,
            "RunAtLoad": true,
            "ThrottleInterval": service.watcher ? 30 : 2,
            "EnvironmentVariables": [
                "MT_SESSION_STATE_FILE": support.appendingPathComponent("session.state").path,
                "MT_MODULE_ID": service.module,
                "MT_CONFIG_FILE": support.appendingPathComponent("config.json").path,
                "MT_LOG_DIR": logs.path,
            ],
            "StandardErrorPath": logs.appendingPathComponent((service.role ?? "ui") + ".stderr.log").path,
        ]
        if service.role == nil || service.watcher { spec["LimitLoadToSessionType"] = "Aqua" }
        if service.role != nil { spec["KeepAlive"] = ["SuccessfulExit": false] }
        if service.watcher { spec["ProcessType"] = "Background" }
        return spec
    }

    private func write(_ spec:[String:Any], to url:URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList:spec, format:.xml, options:0)
        try data.write(to:url, options:.atomic)
        try fileManager.setAttributes([.posixPermissions:0o600], ofItemAtPath:url.path)
    }

    /// Returns launchd's exit status. `print` is silenced; failures are already visible as a
    /// non-zero code, so the card never depends on parsing launchctl's human-readable output.
    private func launchctlStatus(_ arguments:[String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

enum BackgroundRunError: LocalizedError {
    case bootstrap(String, Int32)
    var errorDescription: String? {
        switch self {
        case .bootstrap(let label, let status): "无法注册 \(label)（launchctl \(status)）"
        }
    }
}
