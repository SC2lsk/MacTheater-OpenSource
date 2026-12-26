// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: GameControllerBackend.swift · 责任: 真实手柄后端（GameController 框架 + 热插拔通知，无定时器轮询）

import Foundation
import GameController

/// 基于 GameController 框架的真实手柄后端。
///
/// - 启动时先枚举一次 `GCController.controllers()`，再监听 `GCControllerDidConnect/Disconnect`；
///   T00 结论：程序启动瞬间控制器列表通常为 0，约 1 秒后才收到连接通知，因此热插拔监听是必需的。
/// - 不使用定时器、不轮询控制器；值变化回调由 GameController 派发到本后端的串行队列。
/// - 电量：`GCDeviceBattery` 没有变化回调，只在设备连接时与每次输入回调后读取并在变化时上报。
/// - 连接方式：GameController 未暴露传输类型，按电量状态推断（充电/满电→USB，放电→蓝牙，未知→未知）。
/// - Note: 同型号手柄以连接期后缀区分，不暴露硬件序列号。
public final class GameControllerBackend: GamepadBackend, M09HapticFeedback, @unchecked Sendable {
    private let inputQueue = DispatchQueue(label: "org.mactheater.m09.gamepad.backend", qos: .userInteractive)
    private let lock = NSLock()
    private var handler: (@Sendable (GamepadBackendEvent) -> Void)?
    private var observers: [any NSObjectProtocol] = []
    private var controllers: [String: GCController] = [:]
    private var deviceSnapshots: [String: M09InputDevice] = [:]
    private var batteryReadings: [String: String] = [:]
    private var started = false
    /// 触觉反馈引擎（每个已连接设备一个；不支持触觉时静默 no-op）。
    private let haptics = GamepadHaptics()

    /// 创建真实后端。
    ///
    /// - Note: 无参数；不持有 AppKit 状态，可在探针与 UI 进程内创建。
    private let onReturn: (@MainActor @Sendable () -> Void)?
    private let useOptions: Bool
    // Confined to inputQueue. No polling: one delayed resample per pending edge.
    private var chords: [String: ReturnChord] = [:]
    private var timers: [String: DispatchWorkItem] = [:]

    public init(useOptions: Bool = false, onReturn: (@MainActor @Sendable () -> Void)? = nil) {
        self.useOptions = useOptions
        self.onReturn = onReturn
    }

    public func interruptReturnHolds() {
        inputQueue.async { [weak self] in
            guard let self else { return }
            for timer in timers.values { timer.cancel() }
            timers.removeAll()
            for id in Array(chords.keys) { chords[id]?.cancel() }
        }
    }

    /// 当前已连接设备快照。
    ///
    /// - Returns: 按 id 排序的设备数组。
    /// - Note: 线程安全；数据来自连接通知与按需电量刷新，不主动轮询硬件。
    public func devices() -> [M09InputDevice] {
        lock.withLock { deviceSnapshots.values.sorted { $0.id < $1.id } }
    }

    /// 在最近使用的已连接设备上播放一次轻触觉反馈。
    ///
    /// - Parameter level: 反馈档位。
    /// - Note: 非阻塞、静默失败；不支持触觉的设备/引擎启动失败时什么也不做。
    public func pulse(_ level: M09HapticLevel) {
        haptics.pulse(level)
    }

    /// 启动后端：注册热插拔通知并枚举已连接设备。
    ///
    /// - Parameter handler: 事件回调，在内部串行队列上调用。
    /// - Throws: 重复调用不抛错（第二次被忽略）；当前实现不抛错。
    /// - Note: 全部回调都是事件驱动；空闲期不产生任何周期唤醒。
    public func start(_ handler: @escaping @Sendable (GamepadBackendEvent) -> Void) throws {
        let accepted = lock.withLock { () -> Bool in
            guard !started else { return false }
            started = true
            self.handler = handler
            return true
        }
        guard accepted else { return }
        let center = NotificationCenter.default
        let connect = center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: nil) {
            [weak self] notification in
            guard let controller = notification.object as? GCController else { return }
            self?.handleConnected(controller)
        }
        let disconnect = center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: nil) {
            [weak self] notification in
            guard let controller = notification.object as? GCController else { return }
            self?.handleDisconnected(controller)
        }
        lock.withLock {
            observers = [connect, disconnect]
        }
        // 启动时枚举：已连接设备立即上报；为空也正常（T00：约 1 秒后由热插拔通知补上）。
        for controller in GCController.controllers() {
            handleConnected(controller)
        }
    }

    /// 停止后端并移除全部监听；幂等。
    ///
    /// - Note: 停止后不再调用事件回调；控制器元素回调置空，避免接口关闭后仍收到事件。
    public func stop() {
        let state = lock.withLock { () -> ([any NSObjectProtocol], [GCController]) in
            guard started else { return ([], []) }
            started = false
            handler = nil
            let pendingObservers = observers
            observers = []
            let pendingControllers = Array(controllers.values)
            controllers.removeAll()
            deviceSnapshots.removeAll()
            batteryReadings.removeAll()
            return (pendingObservers, pendingControllers)
        }
        let center = NotificationCenter.default
        for observer in state.0 { center.removeObserver(observer) }
        for controller in state.1 { clearHandlers(controller) }
        inputQueue.async { [weak self] in
            self?.timers.values.forEach { $0.cancel() }
            self?.timers.removeAll(); self?.chords.removeAll()
        }
    }

    // MARK: - 连接与断开

    private func handleConnected(_ controller: GCController) {
        var deviceID = Self.identity(for: controller)
        let isNew = lock.withLock { () -> Bool in
            guard started, !controllers.values.contains(where: { $0 === controller }) else { return false }
            if controllers[deviceID] != nil { deviceID += "-" + UUID().uuidString }
            controllers[deviceID] = controller
            return true
        }
        guard isNew else { return }
        controller.handlerQueue = inputQueue
        bindHandlers(controller, deviceID: deviceID)
        haptics.attach(controller: controller, deviceID: deviceID)
        let reading = Self.batteryReading(controller)
        let device = M09InputDevice(
            id: deviceID,
            vendor: controller.vendorName ?? "",
            category: Self.category(for: controller),
            batteryPercent: reading.percent,
            transport: Self.transport(for: reading))
        let handler = lock.withLock { () -> (@Sendable (GamepadBackendEvent) -> Void)? in
            deviceSnapshots[deviceID] = device
            batteryReadings[deviceID] = Self.batterySignature(reading)
            return self.handler
        }
        handler?(.connected(device))
    }

    private func handleDisconnected(_ controller: GCController) {
        let deviceID = lock.withLock { () -> String? in
            guard let entry = controllers.first(where: { $0.value === controller }) else { return nil }
            controllers.removeValue(forKey: entry.key)
            deviceSnapshots.removeValue(forKey: entry.key)
            batteryReadings.removeValue(forKey: entry.key)
            return entry.key
        }
        guard let deviceID else { return }
        inputQueue.async { [weak self] in
            self?.timers.removeValue(forKey: deviceID)?.cancel()
            self?.chords.removeValue(forKey: deviceID)
        }
        haptics.detach(deviceID: deviceID)
        clearHandlers(controller)
        let handler = lock.withLock { self.handler }
        handler?(.disconnected(deviceID: deviceID))
    }

    // MARK: - 按键与摇杆

    private func bindHandlers(_ controller: GCController, deviceID: String) {
        // Some controllers expose L3 through the physical profile without a typed
        // extended-gamepad thumbstick button. Install exactly one handler either way.
        let leftClick = controller.physicalInputProfile.buttons[GCInputLeftThumbstickButton] ?? controller.extendedGamepad?.leftThumbstickButton
        leftClick?.pressedChangedHandler = { [weak self] _, _, pressed in
            guard let self else { return }
            let timestamp = ProcessInfo.processInfo.systemUptime
            let handler = lock.withLock { self.handler }
            handler?(.leftStickClick(deviceID: deviceID, pressed: pressed, timestamp: timestamp))
        }
        guard let gamepad = controller.extendedGamepad else { return }
        bindButton(gamepad.buttonA, .a, deviceID: deviceID)
        bindButton(gamepad.buttonB, .b, deviceID: deviceID)
        bindButton(gamepad.buttonX, .x, deviceID: deviceID)
        bindButton(gamepad.buttonY, .y, deviceID: deviceID)
        let options = useOptions && gamepad.buttonOptions != nil
        if onReturn != nil {
            let button = options ? gamepad.buttonOptions! : gamepad.buttonMenu
            button.pressedChangedHandler = { [weak self, weak controller] _, _, _ in
                self?.sampleChord(controller, deviceID)
            }
            gamepad.rightTrigger.valueChangedHandler = { [weak self, weak controller] _, _, _ in
                self?.sampleChord(controller, deviceID)
            }
        } else { bindButton(gamepad.rightTrigger, .rt, deviceID: deviceID) }
        if onReturn == nil || options { bindButton(gamepad.buttonMenu, .menu, deviceID: deviceID) }
        if let key = gamepad.buttonOptions, onReturn == nil || !options { bindButton(key, .start, deviceID: deviceID) }
        bindButton(gamepad.leftShoulder, .lb, deviceID: deviceID)
        bindButton(gamepad.rightShoulder, .rb, deviceID: deviceID)
        bindButton(gamepad.leftTrigger, .lt, deviceID: deviceID)
        gamepad.rightThumbstickButton?.pressedChangedHandler = { [weak self] _, _, pressed in
            guard let self else { return }
            let timestamp = ProcessInfo.processInfo.systemUptime
            let handler = lock.withLock { self.handler }
            handler?(.rightStickClick(deviceID: deviceID, pressed: pressed, timestamp: timestamp))
        }
        bindButton(gamepad.dpad.up, .dpadUp, deviceID: deviceID)
        bindButton(gamepad.dpad.down, .dpadDown, deviceID: deviceID)
        bindButton(gamepad.dpad.left, .dpadLeft, deviceID: deviceID)
        bindButton(gamepad.dpad.right, .dpadRight, deviceID: deviceID)
        // 摇杆用合并回调：一次回调同时拿到 x/y，输入源只量化出一个方向，避免两轴各触发一次。
        gamepad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
            self?.reportStick(deviceID: deviceID, x: Double(x), y: Double(y))
        }
    }

    private func sampleChord(_ controller: GCController?, _ id: String) {
        guard let controller, let pad = controller.extendedGamepad,
              lock.withLock({ controllers[id] === controller }) else { return }
        timers.removeValue(forKey: id)?.cancel()
        let key = useOptions ? (pad.buttonOptions ?? pad.buttonMenu) : pad.buttonMenu
        let now = ProcessInfo.processInfo.systemUptime
        let effects = chords[id, default: ReturnChord()].sample(menu: key.isPressed, rt: pad.rightTrigger.value,
                                                                pressed: pad.rightTrigger.isPressed, at: now)
        for effect in effects {
            if effect == .home {
                let identity = ObjectIdentifier(controller)
                Task { @MainActor [weak self] in
                    guard let self, self.lock.withLock({ self.controllers[id].map(ObjectIdentifier.init) == identity }) else { return }
                    self.onReturn?()
                }
            } else {
                let button: GamepadButton = effect == .trigger ? .rt : (key === pad.buttonMenu ? .menu : .start)
                reportButton(deviceID: id, button: button, pressed: true)
                reportButton(deviceID: id, button: button, pressed: false)
            }
        }
        if let due = chords[id]?.deadline {
            let timer = DispatchWorkItem { [weak self, weak controller] in self?.sampleChord(controller, id) }
            timers[id] = timer
            inputQueue.asyncAfter(deadline: .now() + max(0.001, due - now), execute: timer)
        }
    }

    private func bindButton(
        _ element: GCControllerButtonInput,
        _ button: GamepadButton,
        deviceID: String
    ) {
        element.pressedChangedHandler = { [weak self] _, _, pressed in
            self?.reportButton(deviceID: deviceID, button: button, pressed: pressed)
        }
    }

    private func reportButton(deviceID: String, button: GamepadButton, pressed: Bool) {
        // 时间戳在回调进入时立即采样，供输入源测量“回调 → 动作入队”的调度延迟。
        let timestamp = ProcessInfo.processInfo.systemUptime
        let handler = lock.withLock { self.handler }
        handler?(.button(deviceID: deviceID, button: button, pressed: pressed, timestamp: timestamp))
        refreshBattery(deviceID: deviceID)
    }

    private func reportStick(deviceID: String, x: Double, y: Double) {
        let timestamp = ProcessInfo.processInfo.systemUptime
        let handler = lock.withLock { self.handler }
        handler?(.stick(deviceID: deviceID, x: x, y: y, timestamp: timestamp))
        refreshBattery(deviceID: deviceID)
    }

    /// 无电量变化回调，只能在连接时与有输入时刷新；无输入则电量提示可能滞后（已知限制）。
    private func refreshBattery(deviceID: String) {
        guard let controller = lock.withLock({ controllers[deviceID] }) else { return }
        let reading = Self.batteryReading(controller)
        let signature = Self.batterySignature(reading)
        let changed = lock.withLock { () -> M09InputDevice? in
            guard batteryReadings[deviceID] != signature, let device = deviceSnapshots[deviceID] else { return nil }
            batteryReadings[deviceID] = signature
            let next = M09InputDevice(id: device.id, vendor: device.vendor, category: device.category,
                                      batteryPercent: reading.percent, transport: Self.transport(for: reading))
            deviceSnapshots[deviceID] = next
            return next
        }
        guard changed != nil else { return }
        let handler = lock.withLock { self.handler }
        handler?(.battery(deviceID: deviceID, percent: reading.percent, charging: reading.charging))
    }

    private func clearHandlers(_ controller: GCController) {
        controller.physicalInputProfile.buttons[GCInputLeftThumbstickButton]?.pressedChangedHandler = nil
        guard let gamepad = controller.extendedGamepad else { return }
        for element in [gamepad.buttonA, gamepad.buttonB, gamepad.buttonX, gamepad.buttonY,
                        gamepad.buttonMenu, gamepad.leftShoulder, gamepad.rightShoulder,
                        gamepad.leftTrigger, gamepad.rightTrigger,
                        gamepad.dpad.up, gamepad.dpad.down, gamepad.dpad.left, gamepad.dpad.right] {
            element.pressedChangedHandler = nil
        }
        gamepad.buttonOptions?.pressedChangedHandler = nil
        gamepad.rightTrigger.valueChangedHandler = nil
        gamepad.leftThumbstickButton?.pressedChangedHandler = nil
        gamepad.rightThumbstickButton?.pressedChangedHandler = nil
        gamepad.leftThumbstick.valueChangedHandler = nil
    }

    // MARK: - 设备元数据

    private static func category(for controller: GCController) -> M09InputDeviceCategory {
        if controller.extendedGamepad != nil { return .extended }
        if controller.microGamepad != nil { return .micro }
        return .standard
    }

    private static func batteryReading(_ controller: GCController) -> (percent: Int?, charging: Bool) {
        guard let battery = controller.battery, battery.batteryState != .unknown else {
            return (nil, false)
        }
        let percent = min(100, max(0, Int((battery.batteryLevel * 100).rounded())))
        let charging = battery.batteryState == .charging || battery.batteryState == .full
        return (percent, charging)
    }

    private static func batterySignature(_ reading: (percent: Int?, charging: Bool)) -> String {
        "\(reading.percent.map(String.init) ?? "nil")|\(reading.charging ? "1" : "0")"
    }

    /// GameController 未暴露传输类型，按充电状态推断；只用于展示，不参与语义判断。
    private static func transport(for reading: (percent: Int?, charging: Bool)) -> String {
        guard reading.percent != nil else { return "unknown" }
        return reading.charging ? "usb" : "bluetooth"
    }

    /// 稳定设备标识：厂商名 + 产品类别 + 手柄类型做 FNV-1a 哈希，重连后保持一致。
    private static func identity(for controller: GCController) -> String {
        let vendor = controller.vendorName ?? ""
        let shape = controller.extendedGamepad != nil ? "extended"
            : (controller.microGamepad != nil ? "micro" : "standard")
        let raw = "\(vendor)|\(controller.productCategory)|\(shape)"
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return "gp_" + String(hash, radix: 16)
    }
}
