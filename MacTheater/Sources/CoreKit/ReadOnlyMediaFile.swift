// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import Darwin
import Foundation

/// Cancellation releases the waiter, not the worker's file ownership or queue slot.
private final class MediaIOWait<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiter: CheckedContinuation<T, Error>?
    var active: Bool { lock.withLock { !done } }
    func start(_ continuation: CheckedContinuation<T, Error>) -> Bool {
        let accepted = lock.withLock {
            guard !done else { return false }
            waiter = continuation; return true
        }
        if !accepted { continuation.resume(throwing: CancellationError()) }
        return accepted
    }
    func finish(_ result: Result<T, Error>) {
        let continuation = lock.withLock {
            done = true; defer { waiter = nil }; return waiter
        }
        continuation?.resume(with: result)
    }
}

/// One borrowed, read-only descriptor. Keep the owner alive through every consumer,
/// including asynchronous engine teardown. Never convert it back into a mount path.
package final class ReadOnlyMediaFile: Sendable {
    package let descriptor: Int32
    package let size: Int64
    package let identity: MTReadIdentity
    private let uri: Data
    private let statEntry: @Sendable () async throws -> MTBrowseEntry

    private init(_ fd: Int32, size: Int64, identity: MTReadIdentity, uri: String,
                 stat: @escaping @Sendable () async throws -> MTBrowseEntry) {
        descriptor = fd; self.size = size; self.identity = identity
        self.uri = Data(uri.utf8); statEntry = stat
    }
    deinit { close(descriptor) }
    private static var denied: MTError { MTError(code: .nasNotMounted, message: "文件身份或读取授权已失效") }

    private static let workers: OperationQueue = {
        let queue = OperationQueue(); queue.name = "nas.media.read"; queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .utility; return queue
    }()
    private static let slots = DispatchSemaphore(value: 12)
    private static func reserve() -> Bool { slots.wait(timeout: .now()) == .success }
    private static func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard reserve() else { throw MTError(code: .rateLimited, message: "媒体读取队列已满") }
        let pending = MediaIOWait<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard pending.start(continuation) else { slots.signal(); return }
                workers.addOperation {
                    defer { slots.signal() }
                    guard pending.active else { return }
                    pending.finish(Result { try work() })
                }
            }
        } onCancel: { pending.finish(.failure(CancellationError())) }
    }

    /// The callback must query M05 afresh for the original URI (not a cached browse row).
    package static func open(stat: @escaping @Sendable () async throws -> MTBrowseEntry) async throws -> ReadOnlyMediaFile {
        try Task.checkCancellation()
        let entry = try await stat()
        let owner = try await blocking { try acquire(entry, stat: stat) }
        try await owner.validate()
        return owner
    }

    private static func acquire(_ entry: MTBrowseEntry, stat: @escaping @Sendable () async throws -> MTBrowseEntry) throws -> ReadOnlyMediaFile {
        let path = entry.localPath
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard entry.readable, !entry.isDir, let identity = entry.readIdentity,
              path.hasPrefix("/"), path.utf8.count <= 4096, !path.utf8.contains(0), !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw denied }
        // M05 has already canonicalized trusted system aliases above the mount. Do
        // not call realpath here. NAMEI must reject links anywhere in the actual open.
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw denied }
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0, info.st_dev == identity.device, info.st_ino == identity.inode,
              info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { close(fd); throw denied }
        return ReadOnlyMediaFile(fd, size: info.st_size, identity: identity, uri: entry.path, stat: stat)
    }

    package func validate() async throws {
        try Task.checkCancellation()
        let fresh = try await statEntry()
        guard fresh.readable, !fresh.isDir, fresh.readIdentity == identity, Data(fresh.path.utf8) == uri else { throw Self.denied }
        try Task.checkCancellation()
    }

    /// Read one bounded range after reauthorization. The worker retains its
    /// descriptor even if the caller cancels a blocked kernel read.
    package func read(offset: Int64, count: Int) async throws -> Data {
        guard (0...(1 << 20)).contains(count), offset >= 0, offset <= size,
              count <= size - offset else { throw Self.denied }
        try await validate()
        return try await Self.blocking { [self] in
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { raw in
                var done = 0
                while done < count {
                    let n = pread(descriptor, raw.baseAddress!.advanced(by: done), count - done, off_t(offset) + off_t(done))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw Self.denied }
                    done += n
                }
            }
            return data
        }
    }

    /// Bounded, cancellable positional reads. Reauthorize before the next MiB
    /// and before publication; a replaced pathname is never used for data I/O.
    package func data(limit: Int) async throws -> Data {
        guard size <= limit, limit >= 0 else { throw Self.denied }
        var result = Data()
        while result.count < size {
            let offset = result.count, count = min(1 << 20, Int(size) - offset)
            result.append(try await read(offset: Int64(offset), count: count))
        }
        try await validate()
        return result
    }
}
