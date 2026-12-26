// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: GamepadInputSource.swift · 责任: 手柄语义输入源（动作流/状态流、死区与重复节奏、断连/低电量/延迟告警）

import ContractKit
import CoreKit
import Foundation

/// Physical side of an upper shoulder button or trigger.
public enum M09Shoulder: Sendable, Equatable { case left, right }
/// Ordered physical edges and mapped actions for the cinema shell.
public enum M09ShellSignal: Sendable {
    case action(M09InputAction), shoulder(M09Shoulder), confirm(Bool), menu(Bool), cancel
    case trigger(M09Shoulder, mapped: M09InputAction?)
    case stick(x: Double, y: Double), stickMove(M09InputAction)
    case leftStickClick, rightStickClick
}

/// 带来源信息的语义动作事件（动作流之外的旁路流，供探针与状态条展示）。
public struct GamepadActionEvent: Sendable, Equatable {
    /// 语义动作。
    public let action: M09InputAction
    /// 产生动作的设备标识。
    public let deviceID: String
    /// 映射命中的按键；摇杆方向为 `leftStick.*` 虚拟键。
    public let button: GamepadButton
    /// 是否由按住重复产生；边沿触发恒为 `false`。
    public let isRepeat: Bool
    /// 动作入队时的单调时间戳（秒）。
    public let timestamp: TimeInterval

    /// 创建动作事件。
    ///
    /// - Parameters:
    ///   - action: 语义动作。
    ///   - deviceID: 设备标识。
    ///   - button: 映射命中的按键。
    ///   - isRepeat: 是否按住重复。
    ///   - timestamp: 入队单调时间戳。
    /// - Note: 一般由输入源内部产出，测试可直接构造。
    public init(action: M09InputAction, deviceID: String, button: GamepadButton,
                isRepeat: Bool, timestamp: TimeInterval) {
        self.action = action
        self.deviceID = deviceID
        self.button = button
        self.isRepeat = isRepeat
        self.timestamp = timestamp
    }
}

/// 手柄输入源：把后端事件转换为 M09 语义动作与设备状态。
///
/// - 动作流单订阅者；状态流多订阅者；设备断开/重连时流保持存活（不结束）。
/// - 死区 0.25、按主轴量化；方向重复首次 300ms、之后每 120ms；按钮只做边沿触发。
/// - 断连立即上报 `.disconnected` + `MT-09-001` warn 日志 + 键盘兜底文案；
///   低电量（<20%）与调度延迟（>50ms）各记一条 warn，均做去重避免刷屏。
/// - Note: 纯回调驱动：空闲期没有定时器、没有对 GameController 的轮询。
public final class GamepadInputSource: M09ActionSource, M09HapticFeedback, @unchecked Sendable {
    /// 摇杆死区：归一化幅度小于该值不产生方向。
    static let stickDeadzone = 0.25
    /// 方向按住后首次重复的延迟（毫秒）。
    static let repeatInitialDelayMs: Int64 = 300
    /// 首次重复之后每条重复的间隔（毫秒）。
    static let repeatIntervalMs: Int64 = 120
    /// 低电量阈值（百分比，严格小于才告警）。
    static let lowBatteryThresholdPercent = 20
    /// 调度延迟告警阈值（毫秒，严格大于才告警）。
    static let latencyWarnThresholdMs = 50
    /// 同一设备延迟告警节流窗口（秒）：窗口内最多一条，避免刷屏。
    static let latencyWarnSuppressionSeconds: TimeInterval = 60
    /// 断连错误码。`MTErrorCode` 尚无 MT-09 系列，按契约字符串登记值透传。
    static let disconnectErrorCode = "MT-09-001"

    private let backend: any GamepadBackend
    /// 后端的触觉能力；假后端/不支持触觉时为 nil（pulse 静默）。
    private let haptics: (any M09HapticFeedback)?
    private let mapping: GamepadMapping
    private let log: any M09Logging
    private let clock: any GamepadClock
    private let scheduler: any GamepadScheduler
    private let queue = DispatchQueue(label: "org.mactheater.m09.gamepad.source", qos: .userInteractive)
    private let lock = NSLock()

    // Exclusive, ordered output mode. Install before start; callback must not block or re-enter.
    private var shell: (@Sendable (M09ShellSignal,TimeInterval) -> Void)?
    private var shellOwners: [GamepadButton: String] = [:] // processing queue only
    private var pressedLeftSticks = Set<String>() // processing queue only
    private var pressedRightSticks = Set<String>() // processing queue only
    /// Installs an exclusive ordered output before start. The callback must not block or re-enter.
    public func installShellHandler(_ h: @escaping @Sendable (M09ShellSignal,TimeInterval) -> Void) -> Bool {
        lock.withLock { guard !started, !closed, shell == nil, actionSubscriber == nil, detailSubscriber == nil else { return false }; shell = h; return true }
    }
    private func shellHandler() -> (@Sendable (M09ShellSignal,TimeInterval) -> Void)? { lock.withLock { closed ? nil : shell } }
    private func shellHold(_ id: String, _ key: GamepadButton, _ down: Bool, _ timestamp:TimeInterval) -> Bool {
        guard let shell = shellHandler() else { return false }
        let menu = key == .menu && mapping.action(for:key) == .menu
        guard menu || (key == .a && mapping.action(for:key) == .confirm) else { return false }
        if down {
            if let owner = shellOwners[key], owner != id { shellOwners.removeAll(); shell(.cancel,timestamp); return true }
            shellOwners[key] = id
        } else { guard shellOwners[key] == id else { return true }; shellOwners[key] = nil }
        shell(menu ? .menu(down) : .confirm(down),timestamp); return true
    }
    private var started = false
    private var closed = false
    private var actionSubscriber: (id: UUID, sink: AsyncStream<M09InputAction>.Continuation)?
    private var detailSubscriber: (id: UUID, sink: AsyncStream<GamepadActionEvent>.Continuation)?
    private var statusSubscribers: [UUID: AsyncStream<M09InputStatus>.Continuation] = [:]
    private var pendingStatuses: [M09InputStatus]
    private var deviceSnapshots: [String: M09InputDevice] = [:]
    private var pressedButtons: [String: Set<GamepadButton>] = [:]
    private var stickDirections: [String: M09Direction] = [:]
    private var repeatStates: [RepeatKey: RepeatState] = [:]
    private var lastLatencyWarnAt: [String: TimeInterval] = [:]
    private var lowBatteryState: [String: Bool] = [:]

    /// 创建输入源（显式映射）。
    ///
    /// - Parameters:
    ///   - backend: 手柄后端；生产用 `GameControllerBackend`，测试用假后端。
    ///   - mapping: 生效映射；调用方负责只读一次配置。
    ///   - mappingIssues: 映射回退明细；非空时启动记 warn 并在首个状态订阅者上补发 `.mappingFallback`。
    ///   - log: 日志门面；默认写 CoreKit `MTLog`。
    ///   - clock: 单调时钟；默认系统时钟。
    ///   - scheduler: 延迟调度器；默认独立队列的一次性到期调度。
    /// - Note: 构造后需调用 `start()`；`actions()`/`actionEvents()` 首次订阅不会自动启动后端。
    public init(backend: any GamepadBackend,
                mapping: GamepadMapping,
                mappingIssues: [String] = [],
                log: any M09Logging = CoreKitM09Log(),
                clock: any GamepadClock = SystemGamepadClock(),
                scheduler: any GamepadScheduler = DispatchGamepadScheduler()) {
        self.backend = backend
        self.haptics = backend as? (any M09HapticFeedback)
        self.mapping = mapping
        self.log = log
        self.clock = clock
        self.scheduler = scheduler
        if mappingIssues.isEmpty {
            pendingStatuses = []
        } else {
            let detail = mappingIssues.joined(separator: "；")
            pendingStatuses = [.mappingFallback(deviceID: "", detail: GamepadStrings.mappingFallback(detail: detail))]
            log.log(.warn, "input.gamepad.mapping.fallback", [
                "count": "\(mappingIssues.count)",
                "detail": detail,
                "fallback": "default",
            ])
        }
    }

    /// 创建输入源（从配置客户端读取映射，只在初始化时读一次）。
    ///
    /// - Parameters:
    ///   - backend: 手柄后端。
    ///   - config: 配置客户端；读取键 `m09.input.mapping`。
    ///   - log: 日志门面。
    ///   - clock: 单调时钟。
    ///   - scheduler: 延迟调度器。
    /// - Note: 运行中修改配置不生效，重启后生效（DoD 原话）。
    public convenience init(backend: any GamepadBackend,
                            config: any ConfigClient,
                            log: any M09Logging = CoreKitM09Log(),
                            clock: any GamepadClock = SystemGamepadClock(),
                            scheduler: any GamepadScheduler = DispatchGamepadScheduler()) {
        let load = GamepadMapping.load(from: config)
        self.init(backend: backend, mapping: load.mapping, mappingIssues: load.issues,
                  log: log, clock: clock, scheduler: scheduler)
    }

    /// 生效映射（只读快照）。
    ///
    /// - Returns: 初始化时读取的映射；运行中不会变化。
    /// - Note: 供探针与设置页展示。
    public var effectiveMapping: GamepadMapping { mapping }

    /// 启动后端并开始接收事件；幂等。
    ///
    /// - Throws: 无；后端启动失败转为 error 日志，不中断调用方。
    /// - Note: 应在订阅 `actions()` / `statuses()` 之后调用，避免漏掉首批事件。
    public func start() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !closed, !started else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        do {
            try backend.start { [weak self] event in
                self?.enqueue(event)
            }
        } catch {
            lock.withLock { started = false }
            let message = (error as? MTError)?.message ?? error.localizedDescription
            log.log(.error, "input.gamepad.start.failed", ["message": message])
        }
    }

    /// 语义动作流（单订阅者）。
    ///
    /// - Returns: 动作流；重复订阅返回已结束的流；关闭输入源时结束。
    /// - Note: 事件在处理队列产出，订阅方自行 hop 到主线程。
    public func actions() -> AsyncStream<M09InputAction> {
        let (stream, sink) = AsyncStream<M09InputAction>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let id = UUID()
        sink.onTermination = { [weak self] _ in self?.removeActionSubscriber(id) }
        let accepted = lock.withLock { () -> Bool in
            guard !closed, shell == nil, actionSubscriber == nil else { return false }
            actionSubscriber = (id, sink)
            return true
        }
        if !accepted { sink.finish() }
        return stream
    }

    /// 带来源信息的动作流（单订阅者，探针用）。
    ///
    /// - Returns: 动作事件流；重复订阅返回已结束的流；关闭输入源时结束。
    /// - Note: 与 `actions()` 相互独立，二者可同时订阅；状态条请用 `statuses()`。
    public func actionEvents() -> AsyncStream<GamepadActionEvent> {
        let (stream, sink) = AsyncStream<GamepadActionEvent>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let id = UUID()
        sink.onTermination = { [weak self] _ in self?.removeDetailSubscriber(id) }
        let accepted = lock.withLock { () -> Bool in
            guard !closed, shell == nil, detailSubscriber == nil else { return false }
            detailSubscriber = (id, sink)
            return true
        }
        if !accepted { sink.finish() }
        return stream
    }

    /// 设备状态流（多订阅者）。
    ///
    /// - Returns: 状态流；每个订阅者独立；关闭输入源时结束。
    /// - Note: 首个订阅者会收到初始化时积压的 `.mappingFallback`；其余状态不重放。
    public func statuses() -> AsyncStream<M09InputStatus> {
        let (stream, sink) = AsyncStream<M09InputStatus>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let id = UUID()
        var replay: [M09InputStatus] = []
        let accepted = lock.withLock { () -> Bool in
            guard !closed else { return false }
            if statusSubscribers.isEmpty {
                replay = pendingStatuses
                pendingStatuses.removeAll()
            }
            statusSubscribers[id] = sink
            return true
        }
        guard accepted else {
            sink.finish()
            return stream
        }
        sink.onTermination = { [weak self] _ in self?.removeStatusSubscriber(id) }
        for status in replay { sink.yield(status) }
        return stream
    }

    /// 当前已连接设备快照。
    ///
    /// - Returns: 按 id 排序的设备数组；无设备时为空数组。
    /// - Note: 线程安全；不轮询后端，数据来自连接/断开事件。
    public func devices() -> [M09InputDevice] {
        lock.withLock { deviceSnapshots.values.sorted { $0.id < $1.id } }
    }

    /// 1.5.1：AI 手柄按键模拟。把一次物理按键的按下→松开送进与真实手柄**同一条**处理路径
    /// （映射、shell handler、动作流、按住重复与释放都会生效），但不依赖真实设备连接、
    /// 不修改设备列表、不产生 connected/disconnected 状态/告警。
    ///
    /// - Parameters:
    ///   - button: 物理键（按当前生效的 `GamepadMapping` 映射）。
    ///   - holdMilliseconds: 按下到松开的间隔；方向键短按不触发按住重复。
    /// - Returns: 输入源已启动且已有订阅者/外壳 handler 时为 true。
    /// - Note: 必须已在 `start()` 后调用；线程安全，可连续调用多次。
    @discardableResult
    public func simulatePress(_ button: GamepadButton, holdMilliseconds: Int = 60) -> Bool {
        let accepted = lock.withLock { !closed && started && (shell != nil || actionSubscriber != nil) }
        guard accepted else { return false }
        let delay = Int64(min(max(holdMilliseconds, 1), 2_000))
        log.log(.info, "input.gamepad.simulated", ["button": button.rawValue])
        queue.async { [weak self] in
            guard let self else { return }
            let now = self.clock.now()
            self.handleButton(deviceID: Self.simulatedDeviceID, button: button, pressed: true,
                              eventTimestamp: now, now: now, requireKnownDevice: false)
            self.scheduler.schedule(afterMilliseconds: delay) { [weak self] in
                self?.queue.async {
                    guard let self else { return }
                    let now = self.clock.now()
                    self.handleButton(deviceID: Self.simulatedDeviceID, button: button, pressed: false,
                                      eventTimestamp: now, now: now, requireKnownDevice: false)
                }
            }
        }
        return true
    }

    /// 在最近使用的已连接设备上播放一次轻触觉反馈（供键盘/焦点导航的即时反馈）。
    ///
    /// - Parameter level: 反馈档位。
    /// - Note: 转发给后端的触觉能力；后端不支持时静默 no-op，不影响输入处理。
    public func pulse(_ level: M09HapticLevel) {
        haptics?.pulse(level)
    }

    /// 关闭输入源：停止后端、取消重复任务、结束全部流；幂等。
    ///
    /// - Note: 关闭后再次订阅动作流会得到已结束的流。
    public func close() {
        let snapshot = lock.withLock { () -> CloseSnapshot? in
            guard !closed else { return nil }
            closed = true
            started = false
            let action = actionSubscriber
            let detail = detailSubscriber
            let statuses = Array(statusSubscribers.values)
            actionSubscriber = nil
            detailSubscriber = nil
            statusSubscribers = [:]
            pendingStatuses = []
            let repeats = Array(repeatStates.values)
            repeatStates = [:]
            return CloseSnapshot(action: action?.sink, detail: detail?.sink, statuses: statuses, repeats: repeats)
        }
        guard let snapshot else { return }
        backend.stop()
        for state in snapshot.repeats { state.task?.cancel() }
        snapshot.action?.finish()
        snapshot.detail?.finish()
        for sink in snapshot.statuses { sink.finish() }
    }

    deinit { close() }

    // MARK: - 事件入口

    private func enqueue(_ event: GamepadBackendEvent) {
        queue.async { [weak self] in self?.process(event) }
    }

    private func process(_ event: GamepadBackendEvent) {
        let now = clock.now()
        switch event {
        case .connected(let device):
            handleConnected(device)
        case .disconnected(let deviceID):
            handleDisconnected(deviceID)
        case .button(let deviceID, let button, let pressed, let timestamp):
            handleButton(deviceID: deviceID, button: button, pressed: pressed,
                         eventTimestamp: timestamp, now: now)
        case .leftStickClick(let deviceID, let pressed, let timestamp):
            guard isKnownDevice(deviceID) else { return }
            if pressed {
                if pressedLeftSticks.insert(deviceID).inserted, let shell = shellHandler() {
                    log.log(.info, "input.gamepad.l3.pressed", [:])
                    shell(.leftStickClick, timestamp)
                }
            } else { pressedLeftSticks.remove(deviceID) }
        case .rightStickClick(let deviceID, let pressed, let timestamp):
            guard isKnownDevice(deviceID) else { return }
            if pressed {
                if pressedRightSticks.insert(deviceID).inserted { shellHandler()?(.rightStickClick, timestamp) }
            } else { pressedRightSticks.remove(deviceID) }
        case .stick(let deviceID, let x, let y, let timestamp):
            handleStick(deviceID: deviceID, x: x, y: y, eventTimestamp: timestamp, now: now)
        case .battery(let deviceID, let percent, let charging):
            handleBattery(deviceID: deviceID, percent: percent, charging: charging)
        }
    }

    private func handleConnected(_ device: M09InputDevice) {
        let isNew = lock.withLock { () -> Bool in
            let isNew = deviceSnapshots[device.id] == nil
            deviceSnapshots[device.id] = device
            return isNew
        }
        guard isNew else { return }
        log.log(.info, "input.gamepad.connect", [
            "device": device.id,
            "vendor": device.vendor,
            "category": device.category.rawValue,
            "transport": device.transport,
        ])
        emitStatus(.connected(device))
        if let percent = device.batteryPercent {
            evaluateBattery(deviceID: device.id, percent: percent, charging: false)
        }
    }

    private func handleDisconnected(_ deviceID: String) {
        pressedLeftSticks.remove(deviceID)
        pressedRightSticks.remove(deviceID)
        shellOwners.removeAll(); shellHandler()?(.cancel,clock.now())
        let removed = lock.withLock { () -> M09InputDevice? in
            let removed = deviceSnapshots.removeValue(forKey: deviceID)
            pressedButtons.removeValue(forKey: deviceID)
            stickDirections.removeValue(forKey: deviceID)
            for key in repeatStates.keys where key.deviceID == deviceID {
                repeatStates.removeValue(forKey: key)?.task?.cancel()
            }
            lastLatencyWarnAt.removeValue(forKey: deviceID)
            lowBatteryState.removeValue(forKey: deviceID)
            return removed
        }
        // 状态立即上报（远小于 3 秒要求）；错误码按契约固定值 MT-09-001 透传，并附键盘兜底文案。
        let error = MTError(code: Self.disconnectErrorCode,
                            message: GamepadStrings.disconnectMessage,
                            retryable: true)
        log.log(.warn, "input.gamepad.disconnect", [
            "device": deviceID,
            "vendor": removed?.vendor ?? "",
            "code": error.code,
            "message": error.message,
            "retryable": error.retryable ? "true" : "false",
            "hint": GamepadStrings.keyboardFallbackHint,
        ])
        emitStatus(.disconnected(deviceID: deviceID))
    }

    private func handleButton(deviceID: String, button: GamepadButton, pressed: Bool,
                              eventTimestamp: TimeInterval, now: TimeInterval,
                              requireKnownDevice: Bool = true) {
        if requireKnownDevice { guard isKnownDevice(deviceID) else { return } }
        if !pressed {
            lock.withLock {
                var set = pressedButtons[deviceID] ?? []
                set.remove(button)
                pressedButtons[deviceID] = set
            }
            cancelRepeat(deviceID: deviceID, button: button)
            _ = shellHold(deviceID,button,false,eventTimestamp)
            return
        }
        let isNewPress = lock.withLock { () -> Bool in
            var set = pressedButtons[deviceID] ?? []
            let inserted = set.insert(button).inserted
            pressedButtons[deviceID] = set
            return inserted
        }
        guard isNewPress, !shellHold(deviceID,button,true,eventTimestamp) else { return }
        if let shell = shellHandler(), button == .lb || button == .rb {
            shell(.shoulder(button == .lb ? .left : .right),eventTimestamp)
            return // Only physical LB/RB. Never emit an additional mapped seek or repeat.
        }
        if let shell = shellHandler(), button == .lt || button == .rt {
            shell(.trigger(button == .lt ? .left : .right, mapped: mapping.action(for: button)), eventTimestamp)
            noteLatency(deviceID: deviceID, now: now, eventTimestamp: eventTimestamp)
            return // Keep the physical identity even if remapped or disabled outside the browser.
        }
        guard let action = mapping.action(for: button) else { return }
        // 重复节奏只给十字键/摇杆方向类动作；面键/肩键等只做边沿触发（防 A 键双触发）。
        if case .move = action, Self.isDirectionalSource(button) {
            startRepeat(deviceID: deviceID, button: button, timestamp:eventTimestamp)
        }
        emitAction(action, deviceID: deviceID, button: button, isRepeat: false, rawTime:eventTimestamp)
        noteLatency(deviceID: deviceID, now: now, eventTimestamp: eventTimestamp)
    }

    private func handleStick(deviceID: String, x: Double, y: Double,
                             eventTimestamp: TimeInterval, now: TimeInterval) {
        guard isKnownDevice(deviceID) else { return }
        shellHandler()?(.stick(x: x, y: y), eventTimestamp)
        let direction = Self.quantize(x: x, y: y)
        let previous = lock.withLock { () -> M09Direction? in
            let old = stickDirections[deviceID]
            stickDirections[deviceID] = direction
            return old
        }
        guard direction != previous else { return }
        if let previous {
            cancelRepeat(deviceID: deviceID, button: Self.stickButton(for: previous))
        }
        guard let direction else { return }
        let button = Self.stickButton(for: direction)
        guard let action = mapping.action(for: button) else { return }
        if case .move = action {
            startRepeat(deviceID: deviceID, button: button, timestamp:eventTimestamp)
        }
        emitAction(action, deviceID: deviceID, button: button, isRepeat: false, rawTime:eventTimestamp)
        noteLatency(deviceID: deviceID, now: now, eventTimestamp: eventTimestamp)
    }

    private func handleBattery(deviceID: String, percent: Int?, charging: Bool) {
        let updated = lock.withLock { () -> M09InputDevice? in
            guard let device = deviceSnapshots[deviceID] else { return nil }
            let next = M09InputDevice(id: device.id, vendor: device.vendor, category: device.category,
                                      batteryPercent: percent, transport: device.transport)
            deviceSnapshots[deviceID] = next
            return next
        }
        guard updated != nil else { return }
        evaluateBattery(deviceID: deviceID, percent: percent, charging: charging)
    }

    // MARK: - 重复节奏

    private func startRepeat(deviceID: String, button: GamepadButton, timestamp:TimeInterval) {
        let key = RepeatKey(deviceID: deviceID, button: button)
        let state = RepeatState(button:button,pressedAt:timestamp)
        let replaced = lock.withLock { () -> RepeatState? in
            let old = repeatStates[key]
            repeatStates[key] = state
            return old
        }
        replaced?.task?.cancel()
        let task = scheduler.schedule(afterMilliseconds: Self.repeatInitialDelayMs) { [weak self, weak state] in
            guard let self, let state else { return }
            if self.shellHandler() != nil { self.queue.async { self.fireRepeat(key:key,state:state) } } else { self.fireRepeat(key:key,state:state) }
        }
        let accepted = lock.withLock { () -> Bool in
            guard repeatStates[key] === state else { return false }
            state.task = task
            return true
        }
        if !accepted { task.cancel() }
    }

    private func fireRepeat(key: RepeatKey, state: RepeatState) {
        let active = lock.withLock { repeatStates[key] === state }
        guard active else { return }
        guard let action = mapping.action(for: key.button), case .move = action else {
            cancelRepeat(deviceID: key.deviceID, button: key.button)
            return
        }
        emitAction(action, deviceID: key.deviceID, button: key.button, isRepeat: true, rawTime:state.pressedAt)
        let next = scheduler.schedule(afterMilliseconds: Self.repeatIntervalMs) { [weak self, weak state] in
            guard let self, let state else { return }
            if self.shellHandler() != nil { self.queue.async { self.fireRepeat(key:key,state:state) } } else { self.fireRepeat(key:key,state:state) }
        }
        let accepted = lock.withLock { () -> Bool in
            guard repeatStates[key] === state else { return false }
            state.task = next
            return true
        }
        if !accepted { next.cancel() }
    }

    private func cancelRepeat(deviceID: String, button: GamepadButton) {
        let key = RepeatKey(deviceID: deviceID, button: button)
        let state = lock.withLock { repeatStates.removeValue(forKey: key) }
        state?.task?.cancel()
    }

    // MARK: - 告警

    private func evaluateBattery(deviceID: String, percent: Int?, charging: Bool) {
        guard let percent else {
            lock.withLock { _ = lowBatteryState.removeValue(forKey: deviceID) }
            return
        }
        let below = percent < Self.lowBatteryThresholdPercent
        // 只在跨阈值时上报一次；回升后再跌破才会再次告警，避免低电量刷屏。
        let shouldWarn = lock.withLock { () -> Bool in
            let wasBelow = lowBatteryState[deviceID] ?? false
            lowBatteryState[deviceID] = below
            return below && !wasBelow
        }
        guard shouldWarn else { return }
        log.log(.warn, "input.gamepad.lowBattery", [
            "device": deviceID,
            "percent": "\(percent)",
            "thresholdPercent": "\(Self.lowBatteryThresholdPercent)",
            "charging": charging ? "true" : "false",
        ])
        emitStatus(.lowBattery(deviceID: deviceID, percent: percent))
    }

    private func noteLatency(deviceID: String, now: TimeInterval, eventTimestamp: TimeInterval) {
        let observed = (now - eventTimestamp) * 1000
        guard observed > Double(Self.latencyWarnThresholdMs) else { return }
        let observedMs = Int(observed.rounded())
        // 同一设备 60 秒窗口内最多一条，避免系统繁忙时刷屏。
        let shouldWarn = lock.withLock { () -> Bool in
            let last = lastLatencyWarnAt[deviceID] ?? -Self.latencyWarnSuppressionSeconds
            guard now - last >= Self.latencyWarnSuppressionSeconds else { return false }
            lastLatencyWarnAt[deviceID] = now
            return true
        }
        guard shouldWarn else { return }
        log.log(.warn, "input.gamepad.latency", [
            "device": deviceID,
            "observedMs": "\(observedMs)",
            "thresholdMs": "\(Self.latencyWarnThresholdMs)",
        ])
        emitStatus(.latencyWarning(deviceID: deviceID, observedMs: observedMs))
    }

    // MARK: - 输出

    private func emitAction(_ action: M09InputAction, deviceID: String,
                            button: GamepadButton, isRepeat: Bool, rawTime:TimeInterval) {
        if let shell = shellHandler() {
            let fromStick = [.leftStickUp, .leftStickDown, .leftStickLeft, .leftStickRight].contains(button)
            if fromStick, case .move = action { shell(.stickMove(action), rawTime) }
            else { shell(.action(action), rawTime) }
            return
        }
        let sinks = lock.withLock { () -> (action: AsyncStream<M09InputAction>.Continuation?,
                                           detail: AsyncStream<GamepadActionEvent>.Continuation?) in
            (actionSubscriber?.sink, detailSubscriber?.sink)
        }
        _ = sinks.action?.yield(action)
        guard let detail = sinks.detail else { return }
        let event = GamepadActionEvent(action: action, deviceID: deviceID, button: button,
                                       isRepeat: isRepeat, timestamp: clock.now())
        _ = detail.yield(event)
    }

    private func emitStatus(_ status: M09InputStatus) {
        let sinks = lock.withLock { Array(statusSubscribers.values) }
        for sink in sinks { sink.yield(status) }
    }

    private func removeActionSubscriber(_ id: UUID) {
        lock.withLock { if actionSubscriber?.id == id { actionSubscriber = nil } }
    }

    private func removeDetailSubscriber(_ id: UUID) {
        lock.withLock { if detailSubscriber?.id == id { detailSubscriber = nil } }
    }

    private func removeStatusSubscriber(_ id: UUID) {
        lock.withLock { _ = statusSubscribers.removeValue(forKey: id) }
    }

    private func isKnownDevice(_ deviceID: String) -> Bool {
        lock.withLock { deviceSnapshots[deviceID] != nil }
    }

    // MARK: - 纯函数

    /// 摇杆量化：归一化幅度 <0.25 返回 nil；否则按主轴取一个方向（一次输入只产生一个方向）。
    static func quantize(x: Double, y: Double) -> M09Direction? {
        let magnitude = (x * x + y * y).squareRoot()
        guard magnitude >= stickDeadzone else { return nil }
        if abs(x) >= abs(y) { return x >= 0 ? .right : .left }
        return y >= 0 ? .up : .down
    }

    static func stickButton(for direction: M09Direction) -> GamepadButton {
        switch direction {
        case .up: return .leftStickUp
        case .down: return .leftStickDown
        case .left: return .leftStickLeft
        case .right: return .leftStickRight
        }
    }

    static func isDirectionalSource(_ button: GamepadButton) -> Bool {
        switch button {
        case .dpadUp, .dpadDown, .dpadLeft, .dpadRight,
             .leftStickUp, .leftStickDown, .leftStickLeft, .leftStickRight:
            return true
        default:
            return false
        }
    }

    // MARK: - 内部类型

    private struct RepeatKey: Hashable {
        let deviceID: String
        let button: GamepadButton
    }

    private final class RepeatState: @unchecked Sendable {
        let button: GamepadButton
        var task: (any GamepadScheduledTask)?

        let pressedAt: TimeInterval
        init(button: GamepadButton, pressedAt:TimeInterval) { self.button = button; self.pressedAt = pressedAt }
    }

    /// 模拟事件使用的内部设备标识：不进入 `deviceSnapshots`，不会显示成已连接手柄。
    private static let simulatedDeviceID = "ai-simulated-gamepad"

    private struct CloseSnapshot {
        let action: AsyncStream<M09InputAction>.Continuation?
        let detail: AsyncStream<GamepadActionEvent>.Continuation?
        let statuses: [AsyncStream<M09InputStatus>.Continuation]
        let repeats: [RepeatState]
    }
}
