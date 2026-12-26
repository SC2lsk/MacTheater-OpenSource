// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderKeyboardInput.swift · 责任: 键盘兜底（项目规范要求手柄功能必须有无手柄路径）
//
// 只在阅读器打开期间安装窗口级本地监听；关闭即摘除。被消费的按键返回 nil，不再进入 M13 的输入流。
//   Enter / Space / PageDown → 下一张
//   Delete / PageUp          → 上一张
//   Esc                      → 关闭阅读器（回到文件列表）
//   + / =                    → 放大
//   -                        → 缩小
//   0                        → 回到适屏
//   方向键                    → 平移

import AppKit
import Foundation

@MainActor
final class ImageReaderKeyboardInput {
    private weak var controller: ImageReaderController?
    private var monitor: Any?

    init(controller: ImageReaderController) {
        self.controller = controller
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // 本地监听由 AppKit 在主线程回调；NSEvent 不可 Sendable，先取出原始值再进主 actor。
            let keyCode = event.keyCode
            let rawModifiers = event.modifierFlags.rawValue
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated {
                self.consumeKeyDown(keyCode: keyCode, rawModifiers: rawModifiers, isRepeat: isRepeat)
            }
            return consumed ? nil : event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }

    /// 返回是否消费该按键。
    private func consumeKeyDown(keyCode: UInt16, rawModifiers: UInt, isRepeat: Bool) -> Bool {
        guard let controller, controller.isOpen, let app = NSApp, app.isActive,
              let window = app.keyWindow, window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil, app.modalWindow == nil else { return false }
        let modifiers = NSEvent.ModifierFlags(rawValue: rawModifiers)
        guard modifiers.intersection([.command, .control, .option]).isEmpty else { return false }
        switch keyCode {
        case 53: // Esc
            controller.close()
            return true
        case 36, 49, 121: // Return / Space / PageDown
            guard !isRepeat else { return true }
            if modifiers.contains(.shift) { controller.previous() } else { controller.next() }
            return true
        case 51, 116: // Delete / PageUp
            guard !isRepeat else { return true }
            controller.previous()
            return true
        case 24, 69: // = / +（主键盘与数字键盘）
            controller.zoomIn()
            return true
        case 27: // -
            controller.zoomOut()
            return true
        case 29, 82: // 0
            controller.resetView()
            return true
        case 123: // ←
            controller.pan(byViewportFractionX: -0.08, y: 0)
            return true
        case 124: // →
            controller.pan(byViewportFractionX: 0.08, y: 0)
            return true
        case 126: // ↑ 看上方
            controller.pan(byViewportFractionX: 0, y: -0.08)
            return true
        case 125: // ↓ 看下方
            controller.pan(byViewportFractionX: 0, y: 0.08)
            return true
        default:
            return false
        }
    }
}
