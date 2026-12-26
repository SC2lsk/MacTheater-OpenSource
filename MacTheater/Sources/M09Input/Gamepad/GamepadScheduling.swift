// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: GamepadScheduling.swift · 责任: 手柄重复节奏的单调时钟与延迟调度抽象（可注入虚拟时间，便于精确断言）

import Foundation

/// 单调时钟抽象。手柄事件时间戳、延迟测量与告警节流统一使用它。
///
/// - Note: 实现必须是单调不回退的，不得使用会因校时而跳变的墙上时间。
public protocol GamepadClock: Sendable {
    /// 当前单调时间。
    ///
    /// - Returns: 自机器启动起的秒数（与 `ProcessInfo.processInfo.systemUptime` 同源）。
    /// - Throws: 无。
    /// - Note: 线程安全；同一进程内所有调用可比较。
    func now() -> TimeInterval
}

/// 生产时钟：系统单调运行时间。
public struct SystemGamepadClock: GamepadClock {
    /// 创建系统时钟。
    ///
    /// - Note: 无状态，可自由共享。
    public init() {}

    /// 读取系统单调时间。
    ///
    /// - Returns: `ProcessInfo.processInfo.systemUptime` 秒数。
    /// - Throws: 无。
    /// - Note: O(1)，不分配内存。
    public func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}

/// 一次已排定的延迟任务句柄。
public protocol GamepadScheduledTask: Sendable {
    /// 取消任务。
    ///
    /// - Note: 幂等；已执行或已取消时为空操作。取消后回调不再执行。
    func cancel()
}

/// 延迟调度抽象。用于方向按住期间的重复节奏与断连提示节流以外的全部延迟行为。
///
/// - Note: 只在方向按住期间存在待执行任务；空闲期没有任何定时器或轮询。
public protocol GamepadScheduler: Sendable {
    /// 在指定毫秒后执行一次回调。
    ///
    /// - Parameters:
    ///   - milliseconds: 延迟毫秒数；负数按 0 处理。
    ///   - body: 到期回调，可能在调度器内部队列执行，调用方需保证线程安全。
    /// - Returns: 可用于取消的任务句柄。
    /// - Throws: 无。
    /// - Note: 不使用 Foundation 定时器、不轮询；重复节奏由输入源按 300ms/120ms 逐次续排。
    @discardableResult
    func schedule(afterMilliseconds milliseconds: Int64, _ body: @escaping @Sendable () -> Void) -> any GamepadScheduledTask
}

/// 生产调度器：基于独立串行队列的一次性到期回调。
///
/// - Note: 没有长期存活的定时器；方向松开后任务被取消，队列空转不耗 CPU。
public final class DispatchGamepadScheduler: GamepadScheduler, @unchecked Sendable {
    private let queue: DispatchQueue

    /// 创建调度器。
    ///
    /// - Parameter queue: 执行到期回调的串行队列；默认使用独立的用户交互优先级队列。
    /// - Note: 队列不承载其他业务，避免与主线程或配置 I/O 互相阻塞。
    public init(queue: DispatchQueue = DispatchQueue(
        label: "org.mactheater.m09.gamepad.repeat", qos: .userInteractive)) {
        self.queue = queue
    }

    /// 排定一次到期回调。
    ///
    /// - Parameters:
    ///   - milliseconds: 延迟毫秒数；负数按 0 处理。
    ///   - body: 到期回调。
    /// - Returns: 可取消的任务句柄。
    /// - Throws: 无。
    /// - Note: 任务取消后即使已到期也不会执行回调。
    @discardableResult
    public func schedule(
        afterMilliseconds milliseconds: Int64,
        _ body: @escaping @Sendable () -> Void
    ) -> any GamepadScheduledTask {
        let work = DispatchWorkItem(block: body)
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(max(0, milliseconds))), execute: work)
        return DispatchScheduledTask(work: work)
    }
}

/// 生产调度器的任务句柄。
private struct DispatchScheduledTask: GamepadScheduledTask, @unchecked Sendable {
    let work: DispatchWorkItem

    func cancel() { work.cancel() }
}
