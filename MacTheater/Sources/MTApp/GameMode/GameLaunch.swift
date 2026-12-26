// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp/GameMode · 文件: GameLaunch.swift
// 责任: 启动/身份确认失败的可解释分类。纯逻辑，不依赖 AppKit，便于独立测试。
import Foundation

/// 启动游戏时的失败原因。`isUncertain` 的几种是「无法确认游戏状态」：
/// 进程可能已由启动器交接，但我们**不猜**主进程名、不重复拉起；会话保留，手动返回仍可用。
/// 其余为确定性失败：结束本次启动并回到首页。
enum GameLaunchIssue: Error, Equatable, Sendable {
    /// 登记的应用已移动/被替换/签名不符（启动前复核）。
    case appChanged
    /// 同一路径存在多个运行实例，无法确定接管哪个。
    case multipleInstances
    /// 启动器在身份确认前退出（可能已把主游戏交接给别的进程）。
    case launcherExited
    /// 应用已激活，但读不到进程身份（PID/启动时间/Bundle ID/路径）。
    case identityUnreadable
    /// 读到的进程身份（PID/启动时间/Bundle ID/路径）与登记卡片不符。
    case identityMismatch
    /// 时限内未能确认游戏窗口在前台。
    case timedOut
    /// NSWorkspace 启动调用失败。
    case launchFailed

    var isUncertain: Bool {
        switch self {
        case .launcherExited, .identityUnreadable, .identityMismatch: true
        default: false
        }
    }

    /// 失败收尾时是否把影院窗口重新带到前台（启动超时 = 恢复首页）。
    var restoresCinema: Bool { self == .timedOut }

    var title: String {
        switch self {
        case .appChanged: "应用已变化"
        case .multipleInstances: "无法确认游戏状态"
        case .launcherExited: "无法确认游戏状态"
        case .identityUnreadable: "无法确认游戏状态"
        case .identityMismatch: "无法确认游戏状态"
        case .timedOut: "启动超时"
        case .launchFailed: "无法启动游戏"
        }
    }

    var message: String {
        switch self {
        case .appChanged:
            "应用已移动、被替换或签名不符。请移除卡片后重新添加。"
        case .multipleInstances:
            "发现多个同一路径的运行实例，无法确定应接管哪一个。请先关闭多余实例后重试。"
        case .launcherExited:
            "无法确认游戏状态：启动器在确认主游戏进程前已退出。不会猜测进程名，也不会重复启动；请手动切回影院窗口，或使用手机/手柄返回。"
        case .identityUnreadable:
            "无法确认游戏状态：应用已激活，但未能读取其进程身份（PID、启动时间、Bundle ID、路径）。不会猜测其它进程；请手动切回影院窗口，或使用手机/手柄返回。"
        case .identityMismatch:
            "无法确认游戏状态：运行进程的身份与登记卡片不符（应用可能被替换，或 PID 已被复用）。不会猜测其它进程；请手动切回影院窗口，或使用手机/手柄返回。"
        case .timedOut:
            "未能在时限内确认游戏窗口在前台。已恢复影院首页，不会重复启动或结束进程。"
        case .launchFailed:
            "无法启动该应用，请检查游戏安装位置及权限后重试。"
        }
    }
}

/// 启动等待/身份确认的纯判定，供 GameCoordinator 的轮询调用与测试复用。
enum GameLaunchProbe {
    enum Step: Equatable, Sendable {
        case wait
        case active
        case exited
        case cancelled
    }

    /// 每次轮询先看取消，再看进程是否已退出（启动器可能已交接 → 不能当成普通启动成功），
    /// 最后才看是否已到前台。失焦不是退出：只看 `terminated`，不看是否仍在前台。
    static func step(terminated: Bool, active: Bool, cancelled: Bool) -> Step {
        if cancelled { return .cancelled }
        if terminated { return .exited }
        if active { return .active }
        return .wait
    }

    /// 身份确认前进程已退出 → 无法确认（不猜进程）；已确认过身份又观察到退出 → 身份不符/PID 复用。
    static func afterExit(confirmedIdentity: Bool) -> GameLaunchIssue {
        confirmedIdentity ? .identityMismatch : .launcherExited
    }
}

/// 启动策略：普通游戏仍走 NSWorkspace.openApplication（既有路径不变）；
/// Steam 固定走 steam://open/bigpicture，桌面模式已运行时也能切到大屏。
enum GameLaunchStrategy: Equatable, Sendable {
    case application
    case steamBigPicture

    static func forCard(_ card: GameCard) -> GameLaunchStrategy {
        SteamGame.isSteam(card) ? .steamBigPicture : .application
    }

    /// Steam 冷启动（自更新/登录/大屏加载）允许更长；普通游戏沿用 HomeReturnTiming.launchTimeout。
    func launchTimeout(standard: Duration) -> Duration {
        self == .steamBigPicture ? SteamGame.launchTimeout : standard
    }

    /// Steam 是固定、经签名核验的内置卡片，在首页按 A/点击它就是本地确认；不能再弹只有
    /// 键鼠能操作的 NSAlert sheet（纯手柄用户无法确认）。用户自己添加的普通游戏仍保留
    /// 本地确认 sheet。
    var requiresLocalConfirmation: Bool { self == .application }
}

/// 影院窗口 `didBecomeKey` 时的收尾决定（纯逻辑，供 GameCoordinator 观察者与测试）。
enum CinemaKeyDecision: Equatable, Sendable {
    /// 没有已确认的会话（无会话 / 启动还没确认身份）：不处理。
    case ignore
    /// 普通游戏仍存活：用户切回影院窗口 = 手动脱离，不退出游戏（G1 语义）。
    case detach
    /// Steam 仍存活：进入/退出大屏、自更新会短暂把焦点还给影院窗口，不能当作手动脱离，
    /// 否则会提前结束 game-mode suspend 并错过 Steam 完全退出后的自动回首页。
    case keepSteam
    /// 已进入「无法确认游戏状态」：保留原手动返回入口（切回窗口即脱离）。
    case detachUncertain
    /// 已观察到进程退出或身份变化：不要 detach，交给 worker 的退出判定收尾并自动回首页。
    case settleExit
}

enum GameWindowKeyPolicy {
    static func decide(hasActiveToken: Bool, processConfirmed: Bool, uncertain: Bool,
                       processStillRunning: Bool, isSteam: Bool) -> CinemaKeyDecision {
        guard hasActiveToken else { return .ignore }
        if uncertain { return .detachUncertain }
        guard processConfirmed else { return .ignore }
        guard processStillRunning else { return .settleExit }
        return isSteam ? .keepSteam : .detach
    }
}
