// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserTypes.swift · 责任: 外壳输入事件、光标/提示/最近访问等模块内值类型

import ContractKit
import CoreGraphics
import CoreKit
import Foundation

/// 虚拟光标移动方向。
///
/// - Note: 手柄方向映射由外壳完成；M08 只消费语义方向，不读硬件。
public enum MTBrowserDirection: Sendable, Equatable {
    case up, down, left, right
}

/// 外壳 → 浏览器的语义输入。
///
/// - Note: 由外壳把手柄/键盘映射成本类型；M08 不依赖 M09 或 M13 的具体输入源。
/// 连续移动由调用方按其重复策略逐次投递，每次移动一个 `cursorStepPoints`。
public enum MTBrowserInputEvent: Sendable, Equatable {
    /// 移动虚拟光标一步；首次移动会显示光标（兼容旧调用）。
    case move(MTBrowserDirection)
    /// 方向键焦点导航：跳到该方向上最近的可交互元素，光标同步到元素中心；
    /// 没有可跳转元素时回退为移动光标一步。
    case focus(MTBrowserDirection)
    /// 切换当前页面可见视频的播放/暂停（浏览器里的 Start/播放键）。
    case toggleVideoPlayback
    /// A 键：光标隐藏时先显示光标；光标可见时在该位置点击网页元素。
    case confirm
    /// B 键：返回（提示 → 视频全屏 → 页面历史 → 请求外壳退出），不隐藏光标。
    case back
    /// 切换光标显示；用于纯阅读时收起点指针。
    case toggleCursor
    /// 放大一档（25%、50% … 500%，下一档）。
    case zoomIn
    /// 缩小一档（25%、50% … 500%，上一档）。
    case zoomOut
    /// 整页滚动：按视口高度的 80% 滚动页面。
    case scroll(MTBrowserDirection)
    /// LT/RT 离散翻页；B 站顶栏动态面板打开时由面板消费。
    case triggerPage(MTBrowserDirection)
    /// 屏幕键盘提交的一段文本，写入当前网页焦点元素。
    case text(String)
    /// 手机输入法在光标处插入/退格，不整值替换已有内容。
    case remoteText(String, backspaces: Int)
    /// 在当前网页焦点元素上触发回车。
    case pressEnter
    /// 搜索或打开地址：无空格且像域名/带方案时直接打开，否则走搜索模板。
    case search(String)
    /// 切换阅读模式（注入 CSS 的近似实现）。
    case toggleReadingMode
    /// Open/close the native website management overlay.
    case toggleSitePanel
    /// 浏览器专用键：切换当前视频的同窗全屏。
    case toggleVideoFullscreen
}

/// 一次输入处理的结果，供外壳决定是否继续消费该键。
///
/// - Note: `.ignored` 表示 M08 没有处理；外壳可把它留给全局快捷键。
public enum MTBrowserInputOutcome: Sendable, Equatable {
    case ignored
    case cursorShown
    case cursorHidden
    case cursorMoved
    case clicked
    case focusMoved
    case noFocusTarget
    case playbackToggled(Bool)
    case scrolled
    case zoomed(Int)
    case readingMode(Bool)
    case noticeDismissed
    case fullscreenEntered
    case fullscreenExited
    case wentBackPage
    case exitRequested
    case textInserted
    case opened(URL)
}

/// 虚拟光标状态，坐标原点在网页视图左上角，单位为视图点。
struct MTBrowserCursorState: Sendable, Equatable {
    var position: CGPoint = .zero
    var isVisible: Bool = false
    var continuous = false
    var diameterPoints: CGFloat = 60
}

/// 最近访问记录。只记录 http/https 页面，标题变化时以最后一次为准。
struct MTBrowserVisit: Sendable, Codable, Equatable {
    var url: String
    var title: String
    var visitedAt: Date

    /// 创建一条访问记录。
    ///
    /// - Parameters:
    ///   - url: 页面绝对地址字符串。
    ///   - title: 页面标题；空标题使用主机名展示。
    ///   - visitedAt: 访问时间。
    /// - Returns: 新的记录值。
    /// - Throws: 无。
    /// - Note: 纯值类型；持久化由 `BrowserRecentsStore` 负责。
    init(url: String, title: String, visitedAt: Date = Date()) {
        self.url = url
        self.title = title
        self.visitedAt = visitedAt
    }
}

/// 浏览器状态提示：加载过慢、崩溃恢复、导航失败等需要让用户看见的状态。
///
/// - Note: 只承载固定文案与类别，不含网址、页面内容或凭据。
public struct MTBrowserNotice: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case loadingSlow
        case stalledRecovering
        case recovered
        case navigationFailed
        case processRecovering
        case processFailed
        /// 网页 alert / 已取消的 confirm 提示（只读展示）。
        case pageDialog
        /// 用户点击触发的弹窗被拦截。
        case popupBlocked
    }

    public var kind: Kind
    public var title: String
    public var detail: String

    public init(kind: Kind, title: String, detail: String = "") {
        self.kind = kind
        self.title = title
        self.detail = detail
    }
}

/// DRM 降级提示。页面继续显示，提示以覆盖层呈现，保证不出现白屏。
struct MTBrowserDRMNotice: Sendable, Equatable {
    enum Reason: String, Sendable, Equatable {
        case knownSite
        case encryptedMedia
        case unsupportedMedia
        case unsupportedLink
    }

    var reason: Reason
    var host: String
    var title: String
    var detail: String

    /// 创建一条 DRM 提示。
    ///
    /// - Parameters:
    ///   - reason: 触发原因。
    ///   - host: 站点主机名，可为空串。
    ///   - title: 面向用户的中文标题。
    ///   - detail: 面向用户的替代路径说明。
    /// - Returns: 新的提示值。
    /// - Throws: 无。
    /// - Note: 纯值类型；不包含凭据或完整路径。
    init(reason: Reason, host: String, title: String, detail: String) {
        self.reason = reason
        self.host = host
        self.title = title
        self.detail = detail
    }
}

/// 面向上层视图的完整展示状态；由浏览器核心在变化时推送。
struct BrowserDecision: Equatable, Sendable {
    let id: UUID
    let message: String
    /// Non-nil for prompt, nil for confirm.
    let initial: String?
    var isTorrentImport = false
}

struct MTBrowserPresentation: Sendable, Equatable {
    var cursor: MTBrowserCursorState = MTBrowserCursorState()
    var zoomPercent: Int = 100
    var readingMode: Bool = false
    var isVideoFullscreen: Bool = false
    var drmNotice: MTBrowserDRMNotice?
    var recents: [MTBrowserVisit] = []
    var textFieldFocused: Bool = false
    var textFieldLabel: String = ""
    /// 需要用户看见的加载/恢复/失败状态；`nil` 表示正常。
    var notice: MTBrowserNotice?
    /// 当前导航是否已收到主框架 commit（用于加载进度判断与测试）。
    var decision: BrowserDecision?
    var hasCommitted = false
}

/// M08 内部事件：视图据此重绘，外壳据此退出页面。
enum MTBrowserEvent: Sendable, Equatable {
    case presentationChanged(MTBrowserPresentation)
    case exitRequested
}

/// 浏览器设置，来自 M00 注入的配置客户端；缺失或类型不符时逐键回退默认值。
struct MTBrowserSettings: Sendable, Equatable {
    static let zoomRange = 25...500
    static let zoomStep = 25

    static func steppedZoom(from current: Int, increasing: Bool) -> Int {
        let range = zoomRange
        let clamped = min(max(current, range.lowerBound), range.upperBound)
        let step = zoomStep
        return increasing ? min((clamped / step + 1) * step, range.upperBound)
                          : max((clamped - 1) / step * step, range.lowerBound)
    }
    static let cursorStepRange: ClosedRange<CGFloat> = 8...96

    var homeURLString = "about:blank"
    var zoomPercent = 100
    var searchTemplate = "https://www.bing.com/search?q={query}"
    var cursorStepPoints: CGFloat = 28
    var readingMode = false
    /// 方向键焦点导航开关（默认开；用左摇杆精细光标时无冲突）。
    var focusNavigation = true
    /// 加载慢提示阈值（秒），写入配置可缩短测试等待。
    var slowLoadSeconds: Double = 8
    /// 挂起自动恢复阈值（秒）。
    var stallRecoverySeconds: Double = 15

    /// 从配置客户端读取 M08 键；所有值都做防御性钳制。
    ///
    /// - Parameter config: M00 注入的配置客户端；`nil` 时全部使用默认值。
    /// - Returns: 规整后的设置。
    /// - Throws: 无；读取失败按默认值处理。
    /// - Note: 只读配置，不在本方法内写盘。
    static func load(from config: (any ConfigClient)?) -> MTBrowserSettings {
        var settings = MTBrowserSettings()
        guard let config else { return settings }
        let home = config.value("m08.browser.homeUrl", default: settings.homeURLString)
        if let trimmed = MTBrowserHome.normalizedString(home) { settings.homeURLString = trimmed }
        let zoom = config.value("m08.browser.zoomPct", default: settings.zoomPercent)
        settings.zoomPercent = min(max(zoom, zoomRange.lowerBound), zoomRange.upperBound)
        let template = config.value("m08.browser.searchTemplate", default: settings.searchTemplate)
        if let trimmed = MTBrowserHome.normalizedString(template) { settings.searchTemplate = trimmed }
        let step = config.value("m08.browser.cursorStepPoints", default: Int(settings.cursorStepPoints))
        settings.cursorStepPoints = min(max(CGFloat(step), cursorStepRange.lowerBound), cursorStepRange.upperBound)
        settings.readingMode = config.value("m08.browser.readingMode", default: settings.readingMode)
        settings.focusNavigation = config.value("m08.browser.focusNavigation", default: settings.focusNavigation)
        let slow = config.value("m08.browser.loadSlowSec", default: Int(settings.slowLoadSeconds))
        settings.slowLoadSeconds = min(max(Double(slow), 1), 120)
        let stall = config.value("m08.browser.loadStallSec", default: Int(settings.stallRecoverySeconds))
        settings.stallRecoverySeconds = min(max(Double(stall), settings.slowLoadSeconds + 1), 180)
        return settings
    }
}

/// 浏览器运行遥测：本进程/本控制器生命周期内的计数与耗时，用于错误率与恢复效果验收。
///
/// - Note: 只含计数与毫秒，不含网址、标题或页面内容。
public struct MTBrowserTelemetry: Sendable, Equatable {
    var navigations = 0
    var finished = 0
    var failed = 0
    var stalled = 0
    var recoveredStalls = 0
    var processTerminations = 0
    var processRecoveries = 0
    var popupsBlocked = 0
    var clicks = 0
    var focusJumps = 0
    var videoPlaybackToggles = 0
    var jsErrors = 0
    var dialogsSuppressed = 0
    var slowLoads = 0
    var siteProfileApplies = 0
    var lastLoadMs = 0.0
    var totalLoadMs = 0.0
    var loadSamples = 0

    var averageLoadMs: Double {
        loadSamples > 0 ? totalLoadMs / Double(loadSamples) : 0
    }

    /// 失败率（failed / navigations）。
    var failureRate: Double {
        navigations > 0 ? Double(failed) / Double(navigations) : 0
    }
}

/// M08 自检结果：预检面板与门禁读取的可观测项。
struct MTBrowserDiagnostics: Sendable {
    var checks: [MTCheck] = []
    var metrics: [String: Double] = [:]

    /// 组装一个自检项。
    ///
    /// - Parameters:
    ///   - name: 检查项英文名。
    ///   - ok: 是否通过。
    ///   - detail: 失败时的中文说明。
    /// - Returns: 无副作用。
    /// - Throws: 无。
    /// - Note: detail 不得包含凭据或绝对路径。
    mutating func add(_ name: String, ok: Bool, detail: String? = nil) {
        checks.append(MTCheck(name: name, ok: ok, detail: detail))
    }
}
