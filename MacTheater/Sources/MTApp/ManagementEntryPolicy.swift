// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 文件: ManagementEntryPolicy.swift
// 责任: 1.5.0「启动先管理窗口」纯策略（Foundation-only，可离屏测试）。
//
// 状态机：
//   正常启动（无参数；非 --home / --recover-game / --auto-home / --wizard / --connect-nas）
//     ├─ 从未成功确认过「进入主界面」且存在管理窗口 → 只显示管理窗口（影院窗口创建但保持隐藏）
//     ├─ 本 build 已成功确认过（main.entered.<buildToken> == true） → 显示影院主界面
//     └─ 没有管理窗口 / 任何显式入口 → 原行为（显示主界面或走原入口）
//   管理窗口左侧「进入主界面」→ 确认弹窗 → 确认 → enterCinema() → goToCinemaHome(HomeReturnTiming())
//     ├─ 回执 homeReady == false → 留在管理窗口显示原因（不改标记）
//     └─ 回执 homeReady == true  → main.entered.<buildToken> = true、management.fronted.V1.0 = true，
//                                  关闭管理窗口并显示主界面
//   未进入主界面时关闭管理窗口（「稍后配置」/ 关闭按钮）→ 没有其它可见窗口 → NSApp.terminate(nil)
import Foundation

// 1.5.0.33：用户要求「每个版本号的第一次启动都先到管理页面」。标记从固定的
// `main.entered.V1.0` 改为按 build token 隔离；新版本首次正常启动没有本 build 的 key →
// managementOnly；确认进入后写本 build 的 key，同版本之后正常启动直接进主界面。

/// 一次启动时「是否先用管理窗口」判定的输入。
public struct ManagementEntryContext: Equatable, Sendable {
    /// 传给 UI 角色的选项（`--role ui` 之后的部分；正常启动为 `[]`）。
    public var options: [String]
    /// 是否已在当前 build 成功确认过「进入主界面」（管理偏好域 `main.entered.<buildToken>`）。
    public var hasEnteredMain: Bool
    /// 本次启动是否创建了管理窗口（nasHome 存在才有 CinemaManagementWindow）。
    public var managementAvailable: Bool

    public init(options: [String], hasEnteredMain: Bool, managementAvailable: Bool) {
        self.options = options
        self.hasEnteredMain = hasEnteredMain
        self.managementAvailable = managementAvailable
    }
}

public enum ManagementEntryDecision: Equatable, Sendable {
    /// 影院窗口创建但保持隐藏；只显示管理窗口，等用户确认「进入主界面」。
    case managementOnly
    /// 1.5.0 之前的启动行为（显示影院主界面）。
    case main

    public var startsInManagement: Bool { self == .managementOnly }
}

/// 「启动先管理窗口」的纯策略，以及用户文案/偏好键的唯一来源。
public enum ManagementEntryPolicy {
    /// 1.5.0.3–1.5.0.32 的旧标记（已被按 build 隔离的 key 取代；只保留作历史/清理对象）。
    public static let mainEnteredDefaultsKey = "main.entered.V1.0"
    /// 按 build 隔离的「已成功进入主界面」标记前缀。
    public static let mainEnteredDefaultsKeyPrefix = "main.entered."
    /// 1.5.0 之前「首次管理窗口」的标记；成功进入主界面时一并置 true，避免下次又弹管理。
    public static let managementFrontedDefaultsKey = "management.fronted.V1.0"

    public static let enterMainButtonTitle = "进入主界面"
    public static let enterMainCancelTitle = "取消"
    public static let enterMainConfirmationTitle = "进入主界面？"
    public static let enterMainConfirmationMessage = "建议您在完成全部需要键盘鼠标设置的项目后进入主界面。"

    /// 当前 build 的身份：`CFBundleShortVersionString#CFBundleVersion[#dev<MTDevelopmentRevision>]`。
    /// 与 `LaunchServicesCleanup.buildToken` 同义；开发快照用 revision 区分，保证 1.5.0.32→.33 也算新版本。
    public static func buildToken(info: [String: Any]) -> String? {
        func text(_ key: String) -> String {
            if let value = info[key] as? String { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let value = info[key] as? NSNumber { return value.stringValue }
            return ""
        }
        let short = text("CFBundleShortVersionString")
        let build = text("CFBundleVersion")
        let revision = text("MTDevelopmentRevision")
        var parts = [short, build]
        if !revision.isEmpty { parts.append("dev" + revision) }
        let token = parts.filter { !$0.isEmpty }.joined(separator: "#")
        return token.isEmpty ? nil : token
    }

    /// 当前进程的 build token；读不到 Info.plist 时返回 `unknown`（每次启动都会先回管理页，安全侧）。
    public static func currentBuildToken(info: [String: Any]? = nil) -> String {
        buildToken(info: info ?? (Bundle.main.infoDictionary ?? [:])) ?? "unknown"
    }

    /// 本 build 的「已进入主界面」持久化 key。
    public static func mainEnteredDefaultsKey(forBuild build: String) -> String {
        mainEnteredDefaultsKeyPrefix + build
    }

    public static func hasEnteredMain(_ defaults: UserDefaults, build: String) -> Bool {
        defaults.bool(forKey: mainEnteredDefaultsKey(forBuild: build))
    }

    /// 成功确认进入主界面后写本 build 的标记（以及旧 `management.fronted` 兼容标记）。
    public static func markMainEntered(_ defaults: UserDefaults, build: String) {
        defaults.set(true, forKey: mainEnteredDefaultsKey(forBuild: build))
        defaults.set(true, forKey: managementFrontedDefaultsKey)
    }

    /// 判定本次启动是「只显示管理窗口」还是「照原行为进主界面」。
    /// 只有无参数的正常启动、从未成功确认进入过、且存在管理窗口时才走管理窗口：
    /// `--home` / `--recover-game …` / `--auto-home …` / `--wizard` / `--connect-nas` / `--mock` /
    /// `--files` / `--play-file …` 及任何未知选项一律保持原行为（这些入口不弹管理窗口）。
    public static func decide(_ context: ManagementEntryContext) -> ManagementEntryDecision {
        guard context.managementAvailable, !context.hasEnteredMain else { return .main }
        return context.options.isEmpty ? .managementOnly : .main
    }

    /// 未进入主界面时关闭管理窗口（「稍后配置」/ 窗口关闭按钮）：仅当没有其它可见窗口时才退出进程，
    /// 避免留下无窗口的后台进程；已进入主界面后关闭管理窗口（主窗口通常可见）不受影响。
    public static func shouldTerminateAfterManagementClose(hasEnteredMain: Bool,
                                                          hasOtherVisibleWindow: Bool) -> Bool {
        !hasEnteredMain && !hasOtherVisibleWindow
    }

    /// 设置 →「重启并回到管理菜单」：清掉所有版本的「已进入主界面」标记（含旧 V1.0 与
    /// `main.entered.<build>`）以及上次停留的管理页，让下一次正常启动重新走 `managementOnly`。
    public static func resetForManagementRestart(_ defaults: UserDefaults) {
        for key in defaults.dictionaryRepresentation().keys
            where key.hasPrefix(mainEnteredDefaultsKeyPrefix) { defaults.removeObject(forKey: key) }
        defaults.removeObject(forKey: managementFrontedDefaultsKey)
        defaults.removeObject(forKey: "page")
    }

    /// 供「重启并回到管理菜单」使用的 /bin/sh 脚本：等当前进程退出后重新 `open -n` 同一个 app bundle。
    /// （纯字符串生成，Foundation-only，可在离屏测试中校验引号转义。）
    public static func relaunchAfterExitScript(bundlePath: String, pid: Int32) -> String {
        let quoted = "'" + bundlePath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "i=0; while [ $i -lt 120 ] && kill -0 \(pid) 2>/dev/null; do sleep 0.1; i=$((i+1)); done; sleep 0.3; /usr/bin/open -n \(quoted)"
    }
}
