// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Only a direct, unlinked seed read from the app's fixed folder is eligible for cleanup.
struct CinemaManagedSeeds {
    static let limit = 32 * 1024 * 1024
    let directory: URL

    struct Seed: Codable, Equatable, Sendable {
        let name: String
        let device: Int64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanos: Int64
        let createdSeconds: Int64
        let createdNanos: Int64

        fileprivate init(name: String, info: stat) {
            self.name = name
            device = Int64(info.st_dev); inode = UInt64(info.st_ino); size = Int64(info.st_size)
            modifiedSeconds = Int64(info.st_mtimespec.tv_sec); modifiedNanos = Int64(info.st_mtimespec.tv_nsec)
            createdSeconds = Int64(info.st_birthtimespec.tv_sec); createdNanos = Int64(info.st_birthtimespec.tv_nsec)
        }
    }

    func owns(_ url: URL) -> Bool {
        url.isFileURL && url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
            && Self.validName(url.lastPathComponent)
    }

    func read(_ url: URL) throws -> (Data, Seed) {
        guard owns(url) else { throw CocoaError(.fileReadNoPermission) }
        let parent = openDirectory()
        guard parent >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(parent) }
        let name = url.lastPathComponent
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, Self.regularSeed(info) else { throw CocoaError(.fileReadUnknown) }
        let seed = Seed(name: name, info: info)
        let data = try handle.read(upToCount: Self.limit + 1) ?? Data()
        guard !data.isEmpty, data.count == seed.size, fstat(fd, &info) == 0,
              Self.regularSeed(info), Seed(name: name, info: info) == seed else { throw CocoaError(.fileReadUnknown) }
        return (data, seed)
    }

    /// Returns true if this record can be forgotten (removed, absent, or no longer the imported file).
    func removeOriginal(_ seed: Seed) -> Bool {
        guard Self.validName(seed.name) else { return true }
        let parent = openDirectory()
        guard parent >= 0 else { return false }
        defer { close(parent) }
        var info = stat()
        guard fstatat(parent, seed.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard Self.regularSeed(info), Seed(name: seed.name, info: info) == seed else { return true }
        return unlinkat(parent, seed.name, 0) == 0 || errno == ENOENT
    }

    private static func regularSeed(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_size > 0 && info.st_size <= limit
    }

    private static func validName(_ name: String) -> Bool {
        !name.hasPrefix(".") && !name.contains("/") && !name.contains("\0") && (name as NSString).pathExtension.lowercased() == "torrent"
    }

    private func openDirectory() -> Int32 {
        let parts = directory.pathComponents
        guard directory.isFileURL, parts.first == "/", parts.count > 1,
              !parts.contains(".."), !parts.contains(".") else { return -1 }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        for component in parts.dropFirst() {
            let child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard child >= 0 else { return -1 }
            fd = child
        }
        return fd
    }
}
