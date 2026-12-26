// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: CinemaNotificationSuppression.swift · 责任: 前台时挡住其它 App 的系统通知横幅
//
// 需求：影院 App 在前台时，系统不要弹出通知和横幅；App 自己的弹窗必须照常显示。
//
// 做法（不动专注模式、不改系统设置、不需要辅助功能权限、不拦截其它进程）：
// 系统通知横幅由 UserNotificationCenter 以窗口层 8 绘制（低于 Dock 20、菜单栏 24）；
// App 激活时把本进程所有可见窗口抬到 statusWindow+1 = 26，横幅就落到影院/管理窗口下面，
// 用户看不到；App 失活或退出时把每个窗口恢复成原来的 level。
// 因为抬的是 App 自己的窗口，影院窗口内的 SwiftUI 弹窗、音量 HUD，以及管理窗口、
// NAS 登录 sheet 等 App 内窗口都跟着在横幅之上，照常显示；而 TCC 授权、强制退出等
// 系统级安全对话框层级更高，不会被遮住。
//
// 只观察 App 激活状态与窗口 key/main 变化；窗口是 App 自己的，没有跨进程写操作。

import AppKit

@MainActor
public final class CinemaNotificationSuppression {
    /// 系统通知横幅所在层：低于 Dock(20)/菜单栏(24)。仅作注释性常量，不据此拦截。
    public static let bannerLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.modalPanelWindow)))
    /// App 在前台时的窗口层：高于横幅/Dock/菜单栏，低于系统安全对话框与屏幕保护。
    public static let foregroundLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    /// sheet/child 窗口比父窗口再高一层，避免抬层后被子窗口的相对顺序影响。
    public static let childForegroundLevel = NSWindow.Level(rawValue: foregroundLevel.rawValue + 1)
    /// app-modal 的 NSAlert/NSOpenPanel/NSSavePanel：AppKit 在 runModal 时会把窗口 level 强制改回
    /// 系统 modal panel 层，必须比影院窗口更高并持续补扫，否则 App 自己的确认框会被盖住。
    public static let modalForegroundLevel = NSWindow.Level(rawValue: foregroundLevel.rawValue + 2)

    public private(set) var isForeground = false
    /// 系统连接框（SMB / 网络卷）经常低于影院抬高后的窗口。让出期间先恢复原层级。
    private var yielded = false
    public static weak var current: CinemaNotificationSuppression?
    private static var yieldCount = 0

    /// 连接 NAS、以及进入某个文件夹时调用：先把影院窗口让下去，系统对话框才能出现在前面。
    public static func suspendForSystemPrompt() {
        yieldCount += 1
        guard yieldCount == 1 else { return }
        current?.pauseRaising()
    }

    public static func resumeAfterSystemPrompt() {
        yieldCount = max(0, yieldCount - 1)
        guard yieldCount == 0 else { return }
        current?.resumeRaising()
    }

    /// 让出窗口层级，直到 `work` 结束。连接 NAS 和进入文件夹时包住真正访问网络的那一段。
    public static func withSystemPrompt<T>(_ work: () async throws -> T) async rethrows -> T {
        suspendForSystemPrompt()
        do {
            let value = try await work()
            resumeAfterSystemPrompt()
            return value
        } catch {
            resumeAfterSystemPrompt()
            throw error
        }
    }

    private var savedLevels: [ObjectIdentifier: NSWindow.Level] = [:]
    private var observers: [NSObjectProtocol] = []
    private var sweep: Timer?
    private var started = false

    public init() {}

    /// 安装观察者。由壳体在进入 run loop 之前调用一次。
    public func start() {
        guard !started else { return }
        started = true
        Self.current = self
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setForeground(true) }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setForeground(false) }
            },
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.raiseNewWindows() }
            },
            center.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.raiseNewWindows() }
            },
        ]
        setForeground(NSApplication.shared.isActive)
    }

    /// 移除观察者、停表并恢复所有窗口层级。退出前调用。
    public func stop() {
        guard started else { return }
        started = false
        if Self.current === self { Self.current = nil }
        yielded = false
        sweep?.invalidate(); sweep = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        isForeground = false
        restoreLevels()
    }

    /// 进程内窗口层级状态切换（由激活/失活通知驱动，也便于隔离测试直接调用）。
    public func setForeground(_ foreground: Bool) {
        if yielded {
            isForeground = foreground
            return
        }
        guard foreground != isForeground else {
            if foreground { raiseNewWindows() }
            return
        }
        isForeground = foreground
        if foreground {
            raiseNewWindows()
            startSweep()
        } else {
            sweep?.invalidate(); sweep = nil
            restoreLevels()
        }
    }

    /// 把当前可见的本进程窗口抬到前台层级；新出现的窗口（sheet、管理窗口、NSAlert）也会被下一次扫描补上。
    public func raiseNewWindows() {
        guard isForeground, !yielded else { return }
        let windows = NSApplication.shared.windows.filter(\.isVisible)
        let modal = NSApplication.shared.modalWindow
        for window in windows where window.sheetParent == nil && window.parent == nil {
            if window === modal {
                // AppKit 会在 modal 会话里把 alert 的 level 重置回 8；补扫会持续顶回去。
                raise(window, to: Self.modalForegroundLevel)
            } else {
                raise(window, to: Self.foregroundLevel)
            }
        }
        // 父窗口先完成，再处理 sheet/child，保证子窗口始终在父窗口之上。
        for window in windows where window.sheetParent != nil || window.parent != nil {
            raise(window, to: Self.childForegroundLevel)
        }
    }

    /// 恢复所有被抬过的窗口；保留未被本次接管的窗口层。
    public func restoreLevels() {
        guard !savedLevels.isEmpty else { return }
        for window in NSApplication.shared.windows {
            guard let original = savedLevels[ObjectIdentifier(window)] else { continue }
            window.level = original
        }
        savedLevels.removeAll()
    }

    private func raise(_ window: NSWindow, to level: NSWindow.Level) {
        let id = ObjectIdentifier(window)
        if savedLevels[id] == nil { savedLevels[id] = window.level }
        if window.level.rawValue < level.rawValue { window.level = level }
    }

    /// 活跃期间低频补扫新窗口（例如不成为 key 的浮动面板）；层级设置本身是幂等的。
    private func pauseRaising() {
        guard isForeground, !yielded else { return }
        yielded = true
        sweep?.invalidate(); sweep = nil
        restoreLevels()
    }

    private func resumeRaising() {
        guard yielded else { return }
        yielded = false
        let active = isForeground || NSApplication.shared.isActive
        isForeground = false
        setForeground(active)
    }

    private func startSweep() {
        guard sweep == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.raiseNewWindows() }
        }
        RunLoop.main.add(timer, forMode: .common)
        sweep = timer
    }
}
