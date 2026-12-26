// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderGamepadInput.swift · 责任: GameController 驱动——监听手柄、喂给 PadState、按 60Hz 派发连续缩放/平移
//
// A/B/X/Y 与扳机使用 M09 未占用的 valueChangedHandler；阅读器在自己的 60Hz tick
// 读取右摇杆位置以平移画面，不安装右摇杆处理器。

import AppKit
import Foundation
import GameController
import QuartzCore

@MainActor
final class ImageReaderGamepadInput {
    private weak var controller: ImageReaderController?
    private var state: ImageReaderPadState
    private var attached: [ObjectIdentifier: GCController] = [:]
    private var observers: [any NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?
    private var lastTick: CFTimeInterval = 0
    private var started = false

    /// 只在前台、真正可交互的窗口里响应手柄；失焦/有 sheet/modal 时静默。
    /// M13 的 M09 路径有类似守卫，模块自带监听必须自己再做一次，避免后台仍翻页。
    private var acceptsInput: Bool {
        guard let app = NSApp, app.isActive, let window = app.keyWindow else { return false }
        return window.isVisible && !window.isMiniaturized && window.attachedSheet == nil && app.modalWindow == nil
    }

    init(controller: ImageReaderController, config: ImageReaderConfig) {
        self.controller = controller
        self.state = ImageReaderPadState(config: config)
    }

    func start(controllers: [GCController] = GCController.controllers()) {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        // 通知可能在任意线程；只把 Sendable 的 ObjectIdentifier 送进主线程，
        // GCController 本身留在主线程按 id 从当前列表里取，避免跨隔离发送。
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: nil) {
            [weak self] notification in
            guard let controller = notification.object as? GCController else { return }
            let id = ObjectIdentifier(controller)
            Task { @MainActor [weak self] in self?.attach(id: id) }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: nil) {
            [weak self] notification in
            guard let controller = notification.object as? GCController else { return }
            let id = ObjectIdentifier(controller)
            Task { @MainActor [weak self] in self?.detach(id: id) }
        })
        for controller in controllers { attach(controller) }
        startTimer()
    }

    func stop() {
        guard started else { return }
        started = false
        timer?.cancel()
        timer = nil
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
        observers.removeAll()
        for controller in attached.values { clearHandlers(on: controller) }
        attached.removeAll()
        state.reset()
    }

    // MARK: - 设备挂接

    private func attach(_ gcController: GCController) {
        attach(id: ObjectIdentifier(gcController), resolved: gcController)
    }

    private func attach(id: ObjectIdentifier) {
        guard started, attached[id] == nil,
              let gcController = GCController.controllers().first(where: { ObjectIdentifier($0) == id }) else { return }
        attach(id: id, resolved: gcController)
    }

    private func attach(id: ObjectIdentifier, resolved gcController: GCController) {
        // 只绑定一只主手柄，避免两只手柄的 Y/扳机/摇杆被合并成组合输入。
        guard started, attached.isEmpty, let pad = gcController.extendedGamepad else { return }
        attached[id] = gcController

        // 初始状态（阅读器打开时 Y/扳机可能已经按着）。
        _ = state.setButton(.y, pressed: pad.buttonY.isPressed)
        state.setTrigger(.left, value: Double(pad.leftTrigger.value))
        state.setTrigger(.right, value: Double(pad.rightTrigger.value))
        state.setStick(x: 0, y: 0)

        pad.buttonY.valueChangedHandler = { [weak self] _, value, _ in
            let pressed = value > 0.5
            Task { @MainActor [weak self] in self?.handleButton(.y, pressed: pressed) }
        }
        pad.buttonA.valueChangedHandler = { [weak self] _, value, _ in
            let pressed = value > 0.5
            Task { @MainActor [weak self] in self?.handleButton(.a, pressed: pressed) }
        }
        pad.buttonX.valueChangedHandler = { [weak self] _, value, _ in
            let pressed = value > 0.5
            Task { @MainActor [weak self] in self?.handleButton(.x, pressed: pressed) }
        }
        pad.buttonB.valueChangedHandler = { [weak self] _, value, _ in
            let pressed = value > 0.5
            Task { @MainActor [weak self] in self?.handleButton(.b, pressed: pressed) }
        }
        pad.leftTrigger.valueChangedHandler = { [weak self] _, value, _ in
            Task { @MainActor [weak self] in self?.state.setTrigger(.left, value: Double(value)) }
        }
        pad.rightTrigger.valueChangedHandler = { [weak self] _, value, _ in
            Task { @MainActor [weak self] in self?.state.setTrigger(.right, value: Double(value)) }
        }
    }

    private func detach(id: ObjectIdentifier) {
        guard let gcController = attached.removeValue(forKey: id) else { return }
        clearHandlers(on: gcController)
        state.reset()
        // 主手柄断开后，如果还有其它 extendedGamepad，接替主手柄。
        if attached.isEmpty,
           let next = GCController.controllers().first(where: { $0.extendedGamepad != nil }) {
            attach(id: ObjectIdentifier(next))
        }
    }

    /// 只清本模块挂的 valueChangedHandler；M09 的 pressedChangedHandler 保持不动。
    private func clearHandlers(on gcController: GCController) {
        guard let pad = gcController.extendedGamepad else { return }
        pad.buttonY.valueChangedHandler = nil
        pad.buttonA.valueChangedHandler = nil
        pad.buttonX.valueChangedHandler = nil
        pad.buttonB.valueChangedHandler = nil
        pad.leftTrigger.valueChangedHandler = nil
        pad.rightTrigger.valueChangedHandler = nil
    }

    private func handleButton(_ button: ImageReaderPadButton, pressed: Bool) {
        // 先更新状态机，再判断能否执行：失焦期间丢事件会让 Y/B 的按下状态失步
        // （例如 Y 已在失焦时松开，回来只按 RT 仍会被判成“Y 按住”）。
        guard started, let command = state.setButton(button, pressed: pressed), let controller else { return }
        guard acceptsInput else { return }
        controller.handle(command)
    }

    // MARK: - 60Hz 连续动作

    private func startTimer() {
        lastTick = CACurrentMediaTime()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + 1.0 / 60.0, repeating: 1.0 / 60.0, leeway: .milliseconds(2))
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = source
        source.resume()
    }

    private func tick() {
        guard started else { return }
        let now = CACurrentMediaTime()
        let dt = min(0.1, max(0, now - lastTick))
        lastTick = now
        guard dt > 0, acceptsInput, let controller,
              let stick = attached.values.first?.extendedGamepad?.rightThumbstick else { return }
        state.setStick(x: Double(stick.xAxis.value), y: Double(stick.yAxis.value))
        let tick = state.tick(dt: dt)
        if tick.zoomFactor != 1 {
            controller.zoom(byFactor: tick.zoomFactor)
        }
        if tick.isPanning {
            controller.pan(byViewportFractionX: tick.panX, y: tick.panY)
        }
    }
}
