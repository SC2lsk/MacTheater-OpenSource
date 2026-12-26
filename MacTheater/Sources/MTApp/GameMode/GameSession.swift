// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// UI-resident G1 session. Loss of foreground is deliberately not an exit event.
///
/// D3：强制返回影院后，该代游戏标为「已脱离」（detached），而不是 finish 清空——
/// 之后游戏退出只更新卡片，不打断新播放；点击「继续游戏」用 `begin` 创建新代次。
/// 启动后无法确认主进程（启动器退出/身份不符）时进入 `uncertainty`：active 仍占位用于
/// 手动返回，但不接受 `running`（不猜进程），`begin` 也被占位拒绝（不重复拉起）。
struct GameSession {
    struct Token: Equatable, Sendable {
        let game: UUID
        let generation = UUID()
    }
    struct Identity: Equatable, Sendable {
        let pid: Int32
        let started: Date
        let bundle, path: String
    }
    /// 观察一次退出时，调用方该走哪种收尾。
    enum ExitDisposition: Equatable, Sendable {
        /// 不是被跟踪的代次，或观察仍与已确认身份一致（存活）。
        case none
        /// 仍受监督的一代退出：需要收尾并回首页。
        case attached
        /// 已脱离的旧代次退出：只更新卡片，不打断当前页面/新播放。
        case detachedCardOnly
    }

    private(set) var active: Token?
    private(set) var process: Identity?
    /// active 仍非空但身份未确认时的原因（无法确认游戏状态，保留手动返回）。
    private(set) var uncertainty: GameLaunchIssue?
    /// 已脱离（已回到影院）的一代。旧进程退出只刷新卡片。
    private(set) var detached: Token?
    private(set) var detachedProcess: Identity?

    var hasActive: Bool { active != nil }
    var hasDetached: Bool { detached != nil }
    var isUncertain: Bool { uncertainty != nil }

    /// 同一时间只允许一个受监督（启动中/运行中/无法确认）的代次：连点启动合并为一个会话。
    /// 已脱离的旧代次被新代次取代（新 worker 接管对同一游戏的观察）。
    mutating func begin(_ id: UUID) -> Token? {
        guard active == nil else { return nil }
        active = Token(game: id)
        process = nil
        uncertainty = nil
        detached = nil
        detachedProcess = nil
        return active
    }

    mutating func running(_ token: Token, process: Identity) -> Bool {
        guard active == token, self.process == nil, uncertainty == nil else { return false }
        self.process = process
        return true
    }

    /// 启动后无法确认主游戏身份：保留这一代用于手动返回；不猜进程、不重复拉起。
    @discardableResult
    mutating func markUncertain(_ token: Token, _ issue: GameLaunchIssue) -> Bool {
        guard active == token, process == nil, uncertainty == nil, issue.isUncertain else { return false }
        uncertainty = issue
        return true
    }

    /// 已回到影院（强制返回成功，或用户切回影院窗口）：把这一代标为已脱离，不结束游戏。
    @discardableResult
    mutating func detach(_ token: Token) -> Bool {
        guard active == token else { return false }
        detached = token
        detachedProcess = process
        active = nil
        process = nil
        uncertainty = nil
        return true
    }

    /// 只读判定：`observed == nil` 表示当前读不到同一身份（已退出或身份变化）。
    /// 失焦/切应用没有事件，不进这里——只要身份仍一致就是 `.none`（不误退）。
    func exitDisposition(_ token: Token, observed: Identity?) -> ExitDisposition {
        if active == token, let process, observed != process { return .attached }
        if detached == token, let detachedProcess, observed != detachedProcess { return .detachedCardOnly }
        return .none
    }

    /// 仍受监督的一代退出（正常退出/崩溃/PID 复用）：需要走回家收尾。已脱离的旧代次不受影响。
    mutating func endIfExited(_ token: Token, observed: Identity?) -> Bool {
        guard exitDisposition(token, observed: observed) == .attached else { return false }
        active = nil
        process = nil
        return true
    }

    /// 已脱离旧代次退出：只清掉脱离记录并返回 true（调用方刷新卡片）；不得触发回家/收尾。
    mutating func endDetachedIfExited(_ token: Token, observed: Identity?) -> Bool {
        guard exitDisposition(token, observed: observed) == .detachedCardOnly else { return false }
        detached = nil
        detachedProcess = nil
        return true
    }

    mutating func finish(_ token: Token) -> Bool {
        if active == token {
            active = nil; process = nil; uncertainty = nil
            return true
        }
        if detached == token {
            detached = nil; detachedProcess = nil
            return true
        }
        return false
    }

    /// worker 的轮询条件：这一代仍在受监督或已脱离（需继续观察退出以刷新卡片）。
    func isTracking(_ token: Token) -> Bool { active == token || detached == token }
}
