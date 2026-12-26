// SPDX-License-Identifier: GPL-3.0-or-later
// M13 · Cursor policy for a single cinema window, not an app-wide event monitor.
import AppKit

@MainActor final class CinemaCursor {
    private let delay: Duration
    private let overWindow: () -> Bool
    private let setHidden: (Bool) -> Void
    private var foreground = false, hidden = false, finished = false
    private var deadline: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    private var lastMouse: NSPoint?

    convenience init(window: NSWindow) {
        self.init(overWindow: { [weak window] in
            Self.pointerOverCinemaSurface(window)
        }, setHidden: { NSCursor.setHiddenUntilMouseMoves($0) })
    }

    // 影院 UI 全局闲置策略：应用前台且鼠标位于影院表面（含浏览器视频全屏窗口）之上时，
    // 静止 10 秒自动隐藏光标；任何鼠标活动立即恢复显示并重新计时。
    init(delay: Duration = .seconds(10), overWindow: @escaping () -> Bool, setHidden: @escaping (Bool) -> Void) {
        self.delay = delay; self.overWindow = overWindow; self.setHidden = setHidden
    }

    /// 鼠标是否位于影院窗口或其视频全屏/无边框覆盖窗口之上。
    /// 不用 `windowNumber(at:)`：浏览器 WK 全屏窗口会盖住影院窗口，窗口号对不上，空闲隐藏会被跳过。
    static func pointerOverCinemaSurface(_ window: NSWindow?) -> Bool {
        guard NSApp.isActive else { return false }
        let mouse = NSEvent.mouseLocation
        if let window, window.isVisible, window.frame.contains(mouse) { return true }
        return NSApp.windows.contains { candidate in
            guard candidate.isVisible, candidate.frame.contains(mouse) else { return false }
            if candidate.styleMask.contains(.fullScreen) { return true }
            if candidate.sheetParent != nil || candidate is NSPanel { return false }
            guard let screen = candidate.screen else { return false }
            return candidate.frame.equalTo(screen.frame)
                || candidate.frame.contains(screen.frame.insetBy(dx: 2, dy: 2))
        }
    }

    func setForeground(_ value: Bool) {
        guard foreground != value else { return }
        foreground = value
        if foreground { startWatch() } else { stopWatch() }
        reset()
    }
    func pointerActivity(force: Bool = false) {
        guard foreground else { return }
        let mouse = NSEvent.mouseLocation
        // 隐藏光标本身可能补发一次位置不变的 mouseMoved；这种事件不能当成用户活动，否则刚藏住就会被立刻显示。
        if !force, let lastMouse, hypot(mouse.x - lastMouse.x, mouse.y - lastMouse.y) < 1.5 { return }
        reset()
    }

    private func reset() {
        deadline?.cancel(); deadline = nil
        if hidden { setHidden(false); hidden = false }
        lastMouse = NSEvent.mouseLocation
        guard foreground, !finished else { return }
        armHide()
    }

    private func armHide() {
        deadline?.cancel()
        let delay = self.delay
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, !self.finished, self.foreground else { return }
            // 截止时鼠标若不在影院表面上，继续等待，避免一次判定失败后永远不再隐藏。
            guard self.overWindow() else { self.armHide(); return }
            self.setHidden(true); self.hidden = true
        }
    }

    /// 轮询鼠标位置：全屏窗口或不走 MockWindow.sendEvent 的表面也能把移动当成活动；
    /// 隐藏期间若 WebKit/系统把光标重新显示，则在鼠标未移动时再次隐藏。
    private func startWatch() {
        guard watch == nil else { return }
        lastMouse = NSEvent.mouseLocation
        watch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard let self, !self.finished, self.foreground else { return }
                let mouse = NSEvent.mouseLocation
                if let last = self.lastMouse, hypot(mouse.x - last.x, mouse.y - last.y) >= 1.5 {
                    self.pointerActivity()
                    continue
                }
                if self.hidden, self.overWindow() { self.setHidden(true) }
            }
        }
    }

    private func stopWatch() {
        watch?.cancel(); watch = nil
    }

    func finish() {
        guard !finished else { return }
        finished = true
        stopWatch()
        reset()
    }
}
