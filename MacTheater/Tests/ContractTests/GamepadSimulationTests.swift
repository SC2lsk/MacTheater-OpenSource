// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.1：AI `gamepad` 工具的底层——向正在运行的 M09 手柄输入源注入按下→松开，走真实映射/shell 路径。
import Foundation
import Testing
@testable import M09Input

private final class EmptyGamepadBackend: GamepadBackend, @unchecked Sendable {
    func devices() -> [M09InputDevice] { [] }
    func start(_ handler: @escaping @Sendable (GamepadBackendEvent) -> Void) throws {}
    func stop() {}
}

private final class SignalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var signals: [M09ShellSignal] = []
    func append(_ signal: M09ShellSignal) { lock.withLock { signals.append(signal) } }
    var snapshot: [M09ShellSignal] { lock.withLock { signals } }
}

@Test func simulatedGamepadPressUsesRealMappingAndShellSignals() async throws {
    let source = GamepadInputSource(backend: EmptyGamepadBackend(), mapping: .default)
    let log = SignalLog()
    #expect(source.simulatePress(.a) == false, "not started: simulation is refused")
    #expect(source.installShellHandler { signal, _ in log.append(signal) })
    source.start()
    defer { source.close() }

    // 无真实手柄/无 connected：从设备快照可见模拟不会假装连接了手柄。
    #expect(source.devices().isEmpty)
    #expect(source.simulatePress(.a))
    try await Task.sleep(for: .milliseconds(250))
    let afterA = log.snapshot
    #expect(afterA.contains { if case .confirm(true) = $0 { return true }; return false },
            "A maps to confirm-down via current mapping: \(afterA)")
    #expect(afterA.contains { if case .confirm(false) = $0 { return true }; return false },
            "simulated press releases the confirm hold: \(afterA)")
    #expect(source.devices().isEmpty, "simulated press does not add a fake connected device")

    // 方向键走真实 move 映射；短按（60ms）只产生一次按下动作、不触发 300ms 按住重复。
    let before = log.snapshot.count
    #expect(source.simulatePress(.dpadLeft))
    try await Task.sleep(for: .milliseconds(250))
    let directions = log.snapshot.dropFirst(before).filter { if case .action(.move(.left)) = $0 { return true }; return false }
    #expect(directions.count == 1, "short dpad press emits one move: \(Array(log.snapshot.dropFirst(before)))")
    _ = source
}

@Test func simulatedGamepadCanDriveTheTimeoutSafeActionSubscriber() async throws {
    let source = GamepadInputSource(backend: EmptyGamepadBackend(), mapping: .default)
    let stream = source.actions()
    source.start()
    defer { source.close() }
    var iterator = stream.makeAsyncIterator()
    #expect(source.simulatePress(.b))
    let first = await iterator.next()
    #expect(first == .back, "B maps to back via the action stream path: \(String(describing: first))")
}
