// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp/GameMode · 文件: SteamGame.swift
// 责任: 内置 Steam 卡片、大屏幕启动/结束判定与 Steam 专属退出判定的纯逻辑。不依赖 AppKit，可独立测试。
import Foundation
import CoreGraphics
import Security

/// Steam 首页固定卡片。卡片不写入用户 catalog：Steam 已安装且通过 RegisteredGame 的签名/路径
/// 核验时自动出现；未安装/核验失败时不显示（不伪造已安装）。固定 ID 让首页选择与 activeGame
/// 在 reload 之间保持稳定。
enum SteamGame {
    static let bundleID = "com.valvesoftware.steam"
    static let name = "Steam"
    static let defaultAppPath = "/Applications/Steam.app"
    static let cardID = UUID(uuidString: "49ABD137-2C9B-4616-A4D0-F2DE31713C62")!
    /// 打开/切换到大屏幕模式；Steam 已以桌面模式运行时也能切过去。
    static let bigPictureURL = URL(string: "steam://open/bigpicture")!
    /// Steam 启动后会把客户端重执行到 ~/Library/Application Support/Steam/Steam.AppBundle/Steam：
    /// 同一 PID / launchDate，但 bundleURL 与 NSRunningApplication.processIdentifier 会变化。
    static let relocatedBundleSuffix = "/Library/Application Support/Steam/Steam.AppBundle/Steam"
    /// Steam 会话的规范化身份 path：重执行后物理路径变化，不参与身份比较。
    static let trackingPath = "steam:com.valvesoftware.steam"
    /// Steam 冷启动（自更新/登录/大屏加载）常常超过普通游戏的 15 秒等待。
    static let launchTimeout: Duration = .seconds(60)

    static func isSteam(_ card: GameCard) -> Bool { card.bundleID == bundleID }

    /// 窗口 owner 的进程路径是否属于本机 Steam（steam_osx、Steam Helper、ipcserver 都在
    /// /Applications/Steam.app 或 ~/Library/Application Support/Steam/Steam.AppBundle/Steam 内）。
    /// CGWindowList 的 kCGWindowOwnerPID → proc_pidpath 不需要屏幕录制/辅助功能权限，
    /// 也不依赖本地化的窗口标题或进程显示名。
    static func isSteamProcessPath(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        guard !path.isEmpty else { return false }
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        let h = URL(fileURLWithPath: home).standardizedFileURL.path
        return p.hasPrefix(defaultAppPath + "/") || p.hasPrefix(h + relocatedBundleSuffix + "/")
    }

    /// 已由 RegisteredGame（SecStaticCodeCheckValidity + 指定要求 + 路径）核验过的 Steam.app
    /// → 固定内置卡片。只接受固定 /Applications/Steam.app、Valve bundle ID 与非空指定要求；
    /// 任一项不满足返回 nil，不生成卡片。
    static func builtInCard(app: URL, bundleID: String, requirement: String) -> GameCard? {
        let url = app.standardizedFileURL
        guard url.path == defaultAppPath, bundleID == Self.bundleID, !requirement.isEmpty else { return nil }
        return GameCard(id: cardID, name: name, bundleID: bundleID, app: url, signingRequirement: requirement)
    }

    /// Steam 运行中的主应用可能是登记路径，也可能是自更新副本的固定位置。
    static func runtimePathMatches(registeredPath: String, runtimePath: String,
                                   home: String = NSHomeDirectory()) -> Bool {
        let runtime = URL(fileURLWithPath: runtimePath).standardizedFileURL.path
        let registered = URL(fileURLWithPath: registeredPath).standardizedFileURL.path
        if runtime == registered { return true }
        let relocated = URL(fileURLWithPath: home).standardizedFileURL.path + relocatedBundleSuffix
        return runtime == relocated
    }

    /// 只读取指定要求（SecCodeCopyDesignatedRequirement），不做整套资源校验：
    /// Steam 自更新副本没有 _CodeSignature 资源，SecStaticCodeCheckValidity 会失败（-67056），
    /// 但它的指定要求（Valve 团队锚点）与登记时完整校验过的 Steam.app 一致，可逐字比对。
    static func designatedRequirement(at url: URL) -> String? {
        var code: SecStaticCode?, requirement: SecRequirement?, text: CFString?
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, flags, &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, flags, &text) == errSecSuccess, let text else { return nil }
        return text as String
    }

    /// 运行中 bundle 的签名/路径核验。要求：
    /// - bundleID 等于 Steam；
    /// - bundle 路径是登记的 Steam.app，或本机 Steam 自更新副本的固定位置；
    /// - 运行 bundle 的指定要求与已完整校验的登记要求逐字一致（Valve 团队签名锚点）。
    static func runtimeVerified(card: GameCard, bundleID: String?, runtimePath: String?,
                                requirement: String?, home: String = NSHomeDirectory()) -> Bool {
        guard isSteam(card), let bundleID, bundleID == Self.bundleID,
              let runtimePath, !runtimePath.isEmpty,
              let requirement, !requirement.isEmpty, requirement == card.signingRequirement,
              runtimePathMatches(registeredPath: card.app.path, runtimePath: runtimePath, home: home) else {
            return false
        }
        return true
    }

    /// Steam 会话的退出跟踪身份。重执行后 bundleURL / processIdentifier 会变（甚至变成 -1），
    /// 但 launchDate 不变；用 launchDate + 固定 bundle 判断「还是不是同一 Steam 实例」。
    static func trackingIdentity(started: Date) -> GameSession.Identity {
        .init(pid: 0, started: started, bundle: bundleID, path: trackingPath)
    }

    /// launchDate 在重执行后保持不变。用极小容差避免同值往返误差。
    static func sameInstance(observed: Date?, expected: Date, tolerance: TimeInterval = 0.05) -> Bool {
        guard let observed else { return false }
        return abs(observed.timeIntervalSince(expected)) <= tolerance
    }
}

/// 一条 CGWindowList 记录里参与 Big Picture 判定的纯数据（不依赖 AppKit）。
struct SteamWindowSnapshot: Equatable, Sendable {
    let number: Int
    let layer: Int
    let alpha: Double
    let bounds: CGRect
    /// 该窗口当前是否在某个 Space 的屏幕上（kCGWindowIsOnscreen）。
    /// Big Picture 检测忽略它（其它 Space 的大屏也算“还在大屏”）；桌面窗口检测必须为 true。
    let onscreen: Bool

    init(number: Int = 0, layer: Int, alpha: Double, bounds: CGRect, onscreen: Bool = true) {
        self.number = number
        self.layer = layer
        self.alpha = alpha
        self.bounds = bounds
        self.onscreen = onscreen
    }
}

/// Steam「大屏幕模式」窗口的纯几何判定（在真实 Steam / macOS 27.2 / 双屏上实测）：
/// - Big Picture：owner = Steam Helper（进程路径在 Steam.AppBundle 内），layer 0、alpha 1，
///   bounds 与某块显示器 CGDisplayBounds 完全一致（主屏 0,0 1408x881）；窗口名本地化为
///   "Steam 大屏幕模式"、AXFullScreen=1。
/// - 桌面窗口：1280x776@74,30（占主屏 80%；顶部 30pt 菜单栏留空），AXFullScreen=0。
///   缩放到可见区域也只有 1408x776（88%），仍不覆盖整块显示器。
/// 所以只把「覆盖某块完整显示器（≥97% 面积）的 Steam layer-0 窗口」当作 Big Picture：
/// 不依赖本地化窗口标题，也避免误把启动时无窗口/小窗口、或退出动画里实测出现的瞬态窗口
/// （1408x881@1333,0，不覆盖任何显示器）当成大屏仍在。
///
/// 回到窗口模式的第二信号（task-12 补强，真实 Steam 实测）：
/// - Alt+Enter / Exit Big Picture 退出大屏：全屏 BP 窗口消失，同时出现 on-screen 的 Steam
///   桌面主窗口 1280x776@74,30（layer 0、alpha 1，Steam Helper 所有；不是全屏尺寸）。
/// - 从 Big Picture 启动 Steam 游戏（本机实测 东方夜雀食堂）：BP 窗口仍在 optionAll 中
///   （onscreen=false）→ 第一信号本就是 true；**即使**某些 Steam 版本把 BP 窗口彻底销毁，
///   此时也只有游戏窗口、没有 Steam 桌面窗口 → 第二信号为 false，不能判“回到窗口模式”。
/// - 退出游戏回到 BP 的过渡：BP 窗口曾约 2.5 秒不在任何列表（只有 Steam 的隐藏 1x1 窗口），
///   也没有桌面窗口 → 第二信号 false，不会误触发；随后 BP 窗口回来。
/// 因此「BP 结束」必须同时满足：曾见过大屏 → 大屏窗口连缺 N 次 → 且期间有 Steam 桌面窗口。
enum SteamBigPicture {
    static let coverageRatio: CGFloat = 0.97
    static let desktopMinWidth: CGFloat = 300
    static let desktopMinHeight: CGFloat = 200

    static func coversDisplay(_ window: CGRect, _ display: CGRect) -> Bool {
        let area = display.width * display.height
        guard area > 0, window.width > 0, window.height > 0 else { return false }
        let inter = window.intersection(display)
        guard !inter.isNull, !inter.isEmpty else { return false }
        return (inter.width * inter.height) / area >= coverageRatio
    }

    /// `windows` 应为已按 Steam 进程过滤后的窗口（用 optionAll 读取，含其它 Space 的窗口）。
    static func hasFullscreenWindow(_ windows: [SteamWindowSnapshot], displays: [CGRect]) -> Bool {
        guard !displays.isEmpty else { return false }
        return windows.contains { w in
            w.layer == 0 && w.alpha >= 0.9 && displays.contains { coversDisplay(w.bounds, $0) }
        }
    }

    /// 是否存在 Steam 的「桌面窗口模式」主窗口：on-screen、layer 0、可见、普通窗口尺寸
    /// （≥300x200 且不覆盖整块显示器）。用来和「BP 窗口不在」一起确认「回到窗口模式」；
    /// 游戏运行/退出过渡时只有游戏窗口或隐藏小窗，不会命中。
    static func hasDesktopWindow(_ windows: [SteamWindowSnapshot], displays: [CGRect]) -> Bool {
        windows.contains { w in
            guard w.onscreen, w.layer == 0, w.alpha >= 0.9,
                  w.bounds.width >= desktopMinWidth, w.bounds.height >= desktopMinHeight else { return false }
            return !displays.contains { d in
                // 全屏窗口不算桌面窗口；进入/退出 BP 的动画里实测还出现过与显示器同尺寸、
                // 但平移出屏的滑动窗口（1408x881@-1299,0、1408x881@1333,0），同样排除。
                coversDisplay(w.bounds, d)
                    || (abs(w.bounds.width - d.width) <= 2 && abs(w.bounds.height - d.height) <= 2)
            }
        }
    }
}

/// 单次 Steam 会话的 Big Picture 结束状态机（纯逻辑）：
/// - 没确认见过全屏大屏窗口前（启动/加载、只有小窗口或没有窗口）永不判结束；
/// - 曾见过之后，要同时看到「大屏窗口不在」+「Steam 桌面窗口在」连续 `requiredAbsentSamples` 次，
///   才判「回到窗口模式」；大屏窗口不在但没有桌面窗口（从 BP 拉游戏 / 游戏退出过渡 / 完全退出）
///   时缺窗计数清零，保持后台不自动唤起；
/// - 判结束后只触发一次；若之后又看到大屏（例如返回被 sheet 阻塞后用户再次进入大屏）重新布防。
struct SteamBigPictureMonitor: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case none
        /// 曾进入过大屏，现在连续多次看不到全屏大屏窗口 → 回到窗口模式，自动回影院。
        case ended
        /// ended 之后又看到大屏窗口 → 重新布防。
        case reentered
    }

    private(set) var hasSeenBigPicture = false
    private(set) var absentSamples = 0
    private(set) var ended = false
    let requiredAbsentSamples: Int

    init(requiredAbsentSamples: Int = 2) {
        self.requiredAbsentSamples = max(1, requiredAbsentSamples)
    }

    @discardableResult
    mutating func observe(bigPicturePresent: Bool, desktopWindowPresent: Bool) -> Event {
        if bigPicturePresent {
            let wasEnded = ended
            absentSamples = 0
            hasSeenBigPicture = true
            ended = false
            return wasEnded ? .reentered : .none
        }
        guard hasSeenBigPicture, !ended else { return .none }
        // 只有「大屏窗口不在 + Steam 桌面窗口在」同时成立才算缺窗样本：从 BP 拉起游戏时
        // BP 窗口可能消失但没有桌面窗口；此时必须保持后台，不能把影院拉前台。
        guard desktopWindowPresent else {
            absentSamples = 0
            return .none
        }
        absentSamples += 1
        guard absentSamples >= requiredAbsentSamples else { return .none }
        ended = true
        return .ended
    }
}

/// Steam 每轮轮询后的收尾动作（纯逻辑，明确优先级与冲突处理）：
/// 完全退出 > 回到窗口模式 > 不动作；已脱离（手动/手机返回过）的会话绝不再自动唤起。
enum SteamWatchAction: Equatable, Sendable {
    /// 仍 attached 的一代确认完全退出 → finish(activate: true) → returnHome。
    /// 即使同一轮 Big Picture 窗口也消失，也走退出路径（不会重复/抢先自动回前台）。
    case finishAfterExit
    /// 已脱离的旧代次确认完全退出 → 只刷新卡片（D3）。
    case refreshDetachedCard
    /// 仍 attached 且 Big Picture 结束（回到桌面窗口模式）→ returnToCinema(requireGame: true)
    /// 自动回前台/首页（成功即 detach，只触发一次）。
    case autoReturnFromWindowMode
    /// 仍在运行 / 缺窗还没到阈值 / 已脱离 → 不动作。
    case keepRunning

    static func decide(exitDisposition: GameSession.ExitDisposition, attached: Bool,
                       bigPictureEvent: SteamBigPictureMonitor.Event) -> SteamWatchAction {
        switch exitDisposition {
        case .attached:
            return .finishAfterExit
        case .detachedCardOnly:
            return .refreshDetachedCard
        case .none:
            return attached && bigPictureEvent == .ended ? .autoReturnFromWindowMode : .keepRunning
        }
    }
}
