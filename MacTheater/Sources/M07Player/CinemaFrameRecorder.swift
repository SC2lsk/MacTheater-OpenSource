// SPDX-License-Identifier: GPL-3.0-or-later
// Bounded cinema render telemetry. No media identifiers, text from mpv, paths or pixel data in the payload.
import Darwin
import Foundation

struct CinemaFrameStamp: Encodable, Sendable {
    let nextFlags: UInt64?, targetUs: Int64?, renderStartUs: Int64, renderEndUs: Int64, swapReturnUs: Int64, swapIntervalUs: Int64?
}

struct CinemaSourceTiming: Encodable, Sendable {
    let mountSource: Bool, cacheAheadMs: Int64?, pausedForCache: Bool, outputDrops: Int?, decoderDrops: Int?, displayHz: Double?, backingWidth: Int, backingHeight: Int
}
struct CinemaFrameBatch: Encodable, Sendable {
    let schema = 1
    let clock = "mpv monotonic microseconds (not media position)"
    let meaning = "target is a requested presentation time; render and flushBuffer returns are CPU-side boundaries, not decoder/GPU completion or measured scanout"
    let session: UUID, sequence: UInt64, anchorUnixMs: Int64, anchorMpvUs: Int64, skippedBatches: UInt64
    let frames: [CinemaFrameStamp]
    var latestSourceSnapshot: CinemaSourceTiming? = nil
}

/// Called on the render/main actor. Never waits on a file, queue or timer. No samples before a successful video draw.
@MainActor final class CinemaFrameRecorder {
    static let maxRows = 512
    private let submit: @Sendable (CinemaFrameBatch) -> Bool
    private let session = UUID()
    private var anchorUnixMs: Int64 = 0, anchorMpvUs: Int64 = 0
    private var previous: Int64?, sequence: UInt64 = 0, skipped: UInt64 = 0
    var latestSourceSnapshot: CinemaSourceTiming?
    private var rows: [CinemaFrameStamp] = []

    init(submit: @escaping @Sendable (CinemaFrameBatch) -> Bool = { CinemaFrameStore.shared.submit($0) }) {
        self.submit = submit
        rows.reserveCapacity(Self.maxRows)
    }
    func append(flags: UInt64?, target: Int64?, start: Int64, end: Int64, swap: Int64) {
        if previous == nil {
            anchorUnixMs = Int64((Date().timeIntervalSince1970 * 1000).rounded()); anchorMpvUs = swap
        }
        rows.append(.init(nextFlags: flags, targetUs: target, renderStartUs: start, renderEndUs: end,
                          swapReturnUs: swap, swapIntervalUs: previous.map { swap - $0 }))
        previous = swap
        if rows.count >= Self.maxRows || swap - rows[0].renderStartUs >= 5_000_000 { flush() }
    }
    func flush() {
        guard !rows.isEmpty else { return }
        let ok = submit(.init(session: session, sequence: sequence, anchorUnixMs: anchorUnixMs, anchorMpvUs: anchorMpvUs,
                              skippedBatches: skipped, frames: rows, latestSourceSnapshot: latestSourceSnapshot))
        sequence &+= 1; if ok { skipped = 0 } else { skipped &+= 1 }
        rows.removeAll(keepingCapacity: true)
    }
}

/// At most two batches (global, across retired sessions) are pending I/O. On overload drop, never stall playback.
final class CinemaFrameStore: @unchecked Sendable {
    static let shared = CinemaFrameStore()
    static let slotCount = 128
    private let queue = DispatchQueue(label: "MacTheater.CinemaFrameStore", qos: .utility)
    private let slots = DispatchSemaphore(value: 2)

    /// M07 不依赖 MTApp；按宿主包身份选开发/正式数据根。非开发包保持原来的 MacTheater 路径。
    private static var supportRoot: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let development = Bundle.main.bundleIdentifier == "com.mactheater.cinema.development"
            || Bundle.main.infoDictionary?["MTDevelopmentRevision"] != nil
        return base.appendingPathComponent(development ? "MacTheater-Development" : "MacTheater", isDirectory: true)
    }

    func submit(_ batch: CinemaFrameBatch) -> Bool {
        guard slots.wait(timeout: .now()) == .success else { return false }
        queue.async { [self] in
            defer { slots.signal() }
            guard let base = Self.supportRoot,
                  let data = try? JSONEncoder().encode(batch) else { return }
            _ = Self.write(data, under: base)
        }
        return true
    }
    /// Use only private real directories under the channel's application-support root; never follow a final symlink.
    /// flock coordinates concurrent cinema processes. One fixed scratch file bounds crash leftovers as well.
    static func write(_ data: Data, under base: URL) -> Bool {
        guard data.count <= 256 * 1024 else { return false }
        var dir = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard dir >= 0 else { return false }; defer { close(dir) }
        for name in ["Diagnostics", "FrameTiming"] {
            if mkdirat(dir, name, 0o700) != 0 && errno != EEXIST { return false }
            let child = openat(dir, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW); guard child >= 0 else { return false }
            close(dir); dir = child
            var st = stat(); guard fstat(dir, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o022 == 0,
                name != "FrameTiming" || st.st_mode & 0o077 == 0 else { return false }
        }
        guard flock(dir, LOCK_EX | LOCK_NB) == 0 else { return false }
        var slot = "frames-0.json", oldest = timespec(tv_sec: Int.max, tv_nsec: 0)
        for index in 0..<slotCount {
            let candidate = "frames-\(index).json"; var st = stat()
            if fstatat(dir, candidate, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { return false }; slot = candidate; break
            }
            let t = st.st_mtimespec
            if t.tv_sec < oldest.tv_sec || (t.tv_sec == oldest.tv_sec && t.tv_nsec < oldest.tv_nsec) { slot = candidate; oldest = t }
        }
        let scratch = ".frame-partial"
        if unlinkat(dir, scratch, 0) != 0 && errno != ENOENT { return false }
        let fd = openat(dir, scratch, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }; defer { _ = unlinkat(dir, scratch, 0) }
        let ok = data.withUnsafeBytes { block in
            var offset = 0
            while offset < block.count {
                let n = Darwin.write(fd, block.baseAddress!.advanced(by: offset), block.count - offset)
                if n < 0 && errno == EINTR { continue }; guard n > 0 else { return false }; offset += n
            }
            return true
        }
        let closed = close(fd); return ok && closed == 0 && renameat(dir, scratch, dir, slot) == 0
    }
}
