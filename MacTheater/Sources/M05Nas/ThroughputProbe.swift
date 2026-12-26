// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

struct M05ThroughputResult: Codable, Sendable {
    /// Sustained bytes per second, not bits per second. Excludes first byte.
    let bps: Double
    /// Duration of the first one-byte read (milliseconds).
    let latencyMs: Double
    /// Time from the start of file resolution/open until that first read returns.
    let firstByteMs: Double
    /// Bytes actually read, including the first byte (may be short at EOF).
    let sampleBytes: Int
    let cached: Bool
}

final class M05ThroughputProbe: @unchecked Sendable {
    static let maximumSampleBytes = 64 * 1024 * 1024
    private static let chunkBytes = 128 * 1024
    private static let ttl: Duration = .seconds(30)

    private struct Key: Hashable, Sendable {
        let file: M05ReaderKey
        let limit: Int
    }

    private struct Fingerprint: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let seconds: time_t
        let nanoseconds: Int
        let changeSeconds: time_t
        let changeNanoseconds: Int

        init(_ info: Darwin.stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private struct Sample: Sendable {
        let fingerprint: Fingerprint
        let result: M05ThroughputResult
        let expires: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private let read: @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int
    private var cache: [Key: Sample] = [:]
    private var epoch = UUID()

    init(read: @escaping @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int = { Darwin.read($0, $1, $2) }) {
        self.read = read
    }

    func purge(generation: UUID? = nil) {
        lock.withLock {
            epoch = UUID()
            if let generation { cache = cache.filter { $0.key.file.generation != generation } }
            else { cache.removeAll() }
        }
    }

    func probe(
        share _: M05ShareConfiguration, lease: M05MountLease, components: [String], sampleBytes: Int
    ) async throws -> M05ThroughputResult {
        guard (1...Self.maximumSampleBytes).contains(sampleBytes) else { throw M05Failure.invalid }
        return try await M05ReaderIO.run(.sampling) { token in
            let key = Key(file: M05ReaderKey(lease, components), limit: sampleBytes)
            let (cached, epoch) = self.lock.withLock { (self.cache[key], self.epoch) }
            let start = ContinuousClock.now
            return try M05PathResolver.withReadableFile(lease, components, token) { fd in
                let fingerprint = Fingerprint(try M05PathResolver.descriptorInfo(fd))
                if let cached, cached.expires > .now, cached.fingerprint == fingerprint {
                    let result = cached.result
                    return M05ThroughputResult(
                        bps: result.bps, latencyMs: result.latencyMs, firstByteMs: result.firstByteMs,
                        sampleBytes: result.sampleBytes, cached: true
                    )
                }
                let result = try self.measure(fd, limit: sampleBytes, start: start, token: token)
                let end = ContinuousClock.now
                // Do not cache results for a file that changed during sampling.
                if Fingerprint(try M05PathResolver.descriptorInfo(fd)) == fingerprint {
                    try token.check()
                    self.remember(Sample(fingerprint: fingerprint, result: result, expires: end + Self.ttl), key, epoch)
                }
                return result
            }
        }
    }

    private func remember(_ sample: Sample, _ key: Key, _ expectedEpoch: UUID) {
        lock.withLock {
            guard epoch == expectedEpoch else { return }
            if let old = cache[key], old.expires > sample.expires { return }
            cache = cache.filter { $0.value.expires > .now }
            if cache[key] == nil, cache.count >= 128,
               let oldest = cache.min(by: { $0.value.expires < $1.value.expires }) {
                cache.removeValue(forKey: oldest.key)
            }
            cache[key] = sample
        }
    }

    private func measure(
        _ fd: Int32, limit: Int, start: ContinuousClock.Instant, token: M05IOCancellation
    ) throws -> M05ThroughputResult {
        try token.check()
        // Best effort: do not benchmark this machine's file cache when the
        // filesystem supports disabling it. Remote caches still apply.
        _ = fcntl(fd, F_NOCACHE, 1)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: min(Self.chunkBytes, limit), alignment: 16)
        defer { buffer.deallocate() }
        guard let base = buffer.baseAddress else { throw M05Failure.unmounted }
        let firstRead = ContinuousClock.now
        let first = try readChunk(fd, into: base, count: 1, token: token)
        let firstDone = ContinuousClock.now
        if first == 0 {
            // There is no first byte on an empty file; report operation/EOF
            // latency but use zero for both first-byte and sustained throughput.
            return M05ThroughputResult(
                bps: 0, latencyMs: seconds(firstRead.duration(to: firstDone)) * 1000, firstByteMs: 0,
                sampleBytes: 0, cached: false
            )
        }
        var total = first
        var dataEnd = firstDone
        while total < limit {
            let count = min(buffer.count, limit - total)
            let n = try readChunk(fd, into: base, count: count, token: token)
            if n == 0 { break }
            total += n
            dataEnd = .now
        }
        let elapsed = seconds(firstDone.duration(to: dataEnd))
        let bps = elapsed > 0 ? Double(total - first) / elapsed : 0
        return M05ThroughputResult(
            bps: bps, latencyMs: seconds(firstRead.duration(to: firstDone)) * 1000,
            firstByteMs: seconds(start.duration(to: firstDone)) * 1000, sampleBytes: total, cached: false
        )
    }

    private func readChunk(
        _ fd: Int32, into buffer: UnsafeMutableRawPointer, count: Int, token: M05IOCancellation
    ) throws -> Int {
        while true {
            try token.check()
            let result = read(fd, buffer, count)
            let code = errno
            try token.check()
            if result >= 0 { return result }
            if code != EINTR { throw M05PathResolver.failure(code) }
        }
    }

    private func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
