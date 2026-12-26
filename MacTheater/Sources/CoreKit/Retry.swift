// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: CoreKit · 文件: Retry.swift · 责任: 统一重试 / 超时 / 可取消

import Foundation
import ContractKit

/// 按重试序号计算延迟；指数策略倍率为 3（100、300、900 ms）。
public enum MTBackoff: Sendable {
    case none
    case constant(TimeInterval)
    case exponential(base: TimeInterval, max: TimeInterval)

    /// 第 `attempt` 次（从 0 开始）的等待时长，负索引按 0 处理。
    public func delay(attempt: Int) -> TimeInterval {
        switch self {
        case .none: return 0
        case .constant(let seconds): return seconds.isFinite ? Swift.max(0, seconds) : 0
        case .exponential(let base, let limit):
            guard base.isFinite, base > 0, limit.isFinite, limit > 0 else { return 0 }
            return Swift.min(limit, base * pow(3, Double(Swift.max(0, attempt))))
        }
    }
}

/// 仅对标记 retryable 的契约错误重试；maxAttempts 包含首次，取消立即中断退避。
public func withRetry<T: Sendable>(
    maxAttempts: Int = 3,
    backoff: MTBackoff = .exponential(base: 0.1, max: 2.0),
    onRetry: (@Sendable (Int, MTError) -> Void)? = nil,
    _ operation: @Sendable () async throws -> T
) async throws -> T {
    let limit = max(1, maxAttempts)
    for attempt in 0..<limit {
        try Task.checkCancellation()
        do { return try await operation() }
        catch {
            try Task.checkCancellation()
            guard let failure = error as? MTError, failure.retryable, attempt < limit - 1 else { throw error }
            onRetry?(attempt + 1, failure)
            try await Task.sleep(for: .seconds(backoff.delay(attempt: attempt)))
        }
    }
    throw MTError(code: .internalError, message: "重试次数无效")
}

/// 与计时任务竞争；超时抛 MT-00-006，取消所有未完成子任务。操作须支持协作式取消。
public func withTimeout<T: Sendable>(
    _ seconds: TimeInterval,
    _ operation: @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    guard seconds.isFinite, seconds > 0 else { throw MTError(code: .timeout, message: "操作超时") }
    return try await withoutActuallyEscaping(operation) { work in
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw MTError(code: .timeout, message: "操作超时")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return first
        }
    }
}

/// 相同键共享首次调用的结果或错误，不缓存已经完成的作业。
public actor MTSingleFlight {
    private typealias Reply = CheckedContinuation<any Sendable, any Error>
    private struct Flight {
        let type: ObjectIdentifier
        var waiters: [UUID: Reply] = [:]
    }
    private var flights: [String: Flight] = [:]

    public init() {}

    /// 首个调用者执行作业；其他调用者取消只解绑自己的等待，不影响其余订阅者。
    public func run<T: Sendable>(
        key: String,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        if let existing = flights[key] {
            guard existing.type == ObjectIdentifier(T.self) else {
                throw MTError(code: .badRequest, message: "同一作业键的返回类型不一致")
            }
            let token = UUID()
            let value: any Sendable = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (reply: Reply) in
                    flights[key]?.waiters[token] = reply
                }
            } onCancel: { Task { await self.cancel(key, token) } }
            try Task.checkCancellation()
            guard let result = value as? T else { throw MTError(code: .internalError, message: "作业结果类型不符") }
            return result
        }
        flights[key] = Flight(type: ObjectIdentifier(T.self))
        do {
            let result = try await operation()
            for waiter in flights.removeValue(forKey: key)?.waiters.values ?? [:].values {
                waiter.resume(returning: result)
            }
            return result
        } catch {
            for waiter in flights.removeValue(forKey: key)?.waiters.values ?? [:].values {
                waiter.resume(throwing: error)
            }
            throw error
        }
    }

    private func cancel(_ key: String, _ token: UUID) {
        flights[key]?.waiters.removeValue(forKey: token)?.resume(throwing: CancellationError())
    }
}
