// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Lock a sibling, not the JSON inode: Data.write(.atomic) replaces that inode.
/// Never unlink the lock file. Closing the descriptor releases ownership even
/// after a process crash, with no PID file or expiry-based takeover.
final class DownloadStateLease: Sendable {
    private let fd: Int32
    private let lockURL: URL
    let stateURL: URL
    private static let unavailable = M10EngineError.persistenceFailure("无法确认下载状态文件的独占写入权限")

    init(_ url: URL) throws {
        guard url.isFileURL, url.host?.isEmpty != false, !url.hasDirectoryPath,
              !url.path.contains("\0"), url.lastPathComponent != ".", url.lastPathComponent != "..",
              !(url.lastPathComponent.hasPrefix(".") && url.lastPathComponent.lowercased().hasSuffix(".writer.lock")),
              !url.lastPathComponent.isEmpty else { throw Self.unavailable }
        let parent = url.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700]) }
        catch { throw Self.unavailable }
        let directory = parent.resolvingSymlinksInPath()
        stateURL = directory.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        lockURL = directory.appendingPathComponent(".\(url.lastPathComponent).writer.lock", isDirectory: false)
        let descriptor = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw Self.unavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(descriptor)
            if busy { throw M10EngineError.persistenceFailure("另一个下载引擎正在使用此状态文件，请先停止原引擎") }
            throw Self.unavailable
        }
        fd = descriptor
        try validate()
    }

    func validate() throws {
        var held = stat(), named = stat(), state = stat()
        guard fstat(fd, &held) == 0, held.st_mode & S_IFMT == S_IFREG,
              held.st_nlink == 1, held.st_uid == geteuid(), held.st_mode & 0o077 == 0,
              lstat(lockURL.path, &named) == 0, named.st_dev == held.st_dev, named.st_ino == held.st_ino else {
            throw Self.unavailable
        }
        if lstat(stateURL.path, &state) == 0 {
            guard state.st_mode & S_IFMT == S_IFREG, state.st_nlink == 1,
                  state.st_uid == geteuid() else { throw Self.unavailable }
        } else if errno != ENOENT { throw Self.unavailable }
    }

    deinit { close(fd) }
}
