// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Manual UIs may coexist. An automatic Home is admitted only when no UI holds this lock.
/// All copies use the real Darwin per-user temp directory, not caller-provided TMPDIR.
final class CinemaUIPresence {
    private let fd: Int32
    init?(automatic: Bool) {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
        guard n > 1, n <= buf.count else { return nil }
        let dir = open(String(cString: buf), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dir >= 0 else { return nil }; defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return nil }
        let f = openat(dir, DevelopmentChannel.suite("com.mactheater.ui-presence"), O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard f >= 0 else { return nil }
        guard fstat(f, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_nlink == 1,
              flock(f, (automatic || DevelopmentChannel.enabled ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else { close(f); return nil }
        fd = f
    }
    deinit { close(fd) } // Keep the named inode; removing it could split the lock.
}
