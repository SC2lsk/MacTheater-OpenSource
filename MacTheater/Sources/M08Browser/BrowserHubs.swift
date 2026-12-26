// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserHubs.swift · 责任: 跨隔离域的浏览器状态/事件多播广播

import Foundation

/// 浏览器状态广播。`MTBrowserControlling.updates()` 是同步的非隔离方法，
/// 因此状态用锁保护的广播器分发，而不是依赖主线程隔离。
///
/// - Note: 每个订阅者一条独立 `AsyncStream`；注册时先收到当前值；`finish()` 结束全部流。
final class BrowserStateHub: @unchecked Sendable {
    private let lock = NSLock()
    private var current = MTBrowserState.idle
    private var subscribers: [UUID: AsyncStream<MTBrowserState>.Continuation] = [:]
    private var finished = false

    /// 读取当前状态。
    ///
    /// - Returns: 最近一次发布的状态。
    /// - Throws: 无。
    /// - Note: 线程安全。
    func snapshot() -> MTBrowserState {
        lock.withLock { current }
    }

    /// 发布新状态。
    ///
    /// - Parameter state: 新状态。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 只向仍存活的订阅者投递。
    func publish(_ state: MTBrowserState) {
        let continuations = lock.withLock { () -> [AsyncStream<MTBrowserState>.Continuation] in
            guard !finished else { return [] }
            current = state
            return Array(subscribers.values)
        }
        for continuation in continuations { continuation.yield(state) }
    }

    /// 新建一个订阅流。
    ///
    /// - Returns: 先重放当前值、随后接收变化的状态流。
    /// - Throws: 无。
    /// - Note: 线程安全；消费流终止后自动注销。
    func subscribe() -> AsyncStream<MTBrowserState> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                _ = self.lock.withLock { self.subscribers.removeValue(forKey: id) }
            }
            let accepted = lock.withLock {
                guard !finished else { return false }
                // Queue the replay before publishing writers can discover this subscriber.
                // No consumer can cancel the continuation until this builder returns.
                continuation.yield(current)
                subscribers[id] = continuation
                return true
            }
            if !accepted { continuation.finish() }
        }
    }

    /// 结束全部订阅并丢弃后续发布。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等；关闭后仍可读取 `snapshot()`。
    func finish() {
        let continuations = lock.withLock { () -> [AsyncStream<MTBrowserState>.Continuation] in
            guard !finished else { return [] }
            finished = true
            let values = Array(subscribers.values)
            subscribers.removeAll()
            return values
        }
        for continuation in continuations { continuation.finish() }
    }
}

/// 浏览器界面事件广播（展示状态变化、退出请求）。
///
/// - Note: 没有重放；订阅者只在订阅后收到新事件。与 `BrowserStateHub` 同样用锁保证线程安全。
final class BrowserEventHub: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<MTBrowserEvent>.Continuation] = [:]
    private var finished = false

    /// 发布一个界面事件。
    ///
    /// - Parameter event: 事件值。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 线程安全；无订阅者时丢弃。
    func publish(_ event: MTBrowserEvent) {
        let continuations = lock.withLock { Array(subscribers.values) }
        for continuation in continuations { continuation.yield(event) }
    }

    /// 新建一个订阅流。
    ///
    /// - Returns: 后续事件流。
    /// - Throws: 无。
    /// - Note: 线程安全；消费流终止后自动注销。
    func subscribe() -> AsyncStream<MTBrowserEvent> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                _ = self.lock.withLock { self.subscribers.removeValue(forKey: id) }
            }
            let accepted = lock.withLock {
                guard !finished else { return false }
                subscribers[id] = continuation
                return true
            }
            if !accepted { continuation.finish() }
        }
    }

    /// 结束全部订阅并丢弃后续发布。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等。
    func finish() {
        let continuations = lock.withLock { () -> [AsyncStream<MTBrowserEvent>.Continuation] in
            guard !finished else { return [] }
            finished = true
            let values = Array(subscribers.values)
            subscribers.removeAll()
            return values
        }
        for continuation in continuations { continuation.finish() }
    }
}
