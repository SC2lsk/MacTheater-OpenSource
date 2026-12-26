// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import M13Shell

/// Per-day, 7-slot local diagnostics with hard byte limits. Only state edges, never screen/film names or input.
@MainActor final class ProjectionPowerLog {
    private let base: URL?
    /// 默认跟着当前通道的数据根：开发包写 `MacTheater-Development`，正式包写 `MacTheater`。
    init(base: URL? = DevelopmentChannel.support) { self.base = base }
    struct Row: Encodable { let unixTime: TimeInterval, pid: Int32, desired: Bool, heldAny: Bool, state: CinemaProjectionState }
    func record(_ state: CinemaProjectionState, held: Bool) {
        guard let base else { return }
        let now = Date().timeIntervalSince1970, day = Int(now / 86400)
        let row = Row(unixTime: now, pid: getpid(), desired: state.eligible, heldAny: held, state: state)
        guard var bytes = try? JSONEncoder().encode(row) else { return }; bytes.append(10)
        var dir = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard dir >= 0 else { return }; defer { close(dir) }
        for name in ["Diagnostics", "ProjectionPower"] {
            if mkdirat(dir, name, 0o700) != 0 && errno != EEXIST { return }
            let next = openat(dir, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW); guard next >= 0 else { return }
            close(dir); dir = next; var st = stat()
            guard fstat(dir, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o022 == 0,
                  name != "ProjectionPower" || st.st_mode & 0o077 == 0 else { return }
        }
        let fd = openat(dir, "day-\(day % 7).jsonl", O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_APPEND, 0o600)
        guard fd >= 0 else { return }; defer { close(fd) }; var st = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0,
              st.st_uid == geteuid(), st.st_nlink == 1 else { return }
        if Int(st.st_mtimespec.tv_sec / 86400) != day || st.st_size + Int64(bytes.count) > 256 * 1024 { guard ftruncate(fd, 0) == 0 else { return } }
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }
}
