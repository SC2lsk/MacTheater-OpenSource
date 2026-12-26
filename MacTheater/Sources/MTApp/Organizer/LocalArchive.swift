// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import CryptoKit

/// Existing local roots only. No NAS fallback, no move, no overwrite and no
/// source deletion. Relative components are resolved from held descriptors.
struct LocalArchive: Sendable {
    enum Issue: Error, Equatable { case unsafe, overlap, revoked, changed, conflict, quota, io, verification, uncertain }
    struct Identity: Equatable, Codable, Sendable {
        let volume: Int32
        let inode: UInt64
        init(_ s: stat) { volume = s.st_dev; inode = s.st_ino }
    }
    struct Item: Equatable, Codable, Sendable {
        let path: [String]
        let identity: Identity
        let bytes: Int64
        let modified, nanos: Int
        init(_ path: [String], _ s: stat) {
            self.path = path; identity = Identity(s); bytes = s.st_size
            modified = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
        }
    }
    struct Receipt: Codable, Sendable { let digest: String; let existing: Bool }
    private static let dirFlags = O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC
    private static let readFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    private static func info(_ fd: Int32) throws -> stat {
        var s = stat()
        guard fstat(fd, &s) == 0 else { throw Issue.io }
        return s
    }
    private static func regular(_ fd: Int32) throws -> stat {
        let s = try info(fd)
        guard s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1 else { throw Issue.unsafe }
        return s
    }
    private static func valid(_ component: String) -> Bool {
        !component.isEmpty && component.utf8.count <= 255 && !component.hasPrefix(".") &&
        !component.contains("/") && !component.contains("\\") && !component.contains(":") &&
        component.rangeOfCharacter(from: .controlCharacters) == nil
    }

    struct Root: Equatable, Codable, Sendable {
        let url: URL
        let identity: Identity
        let generation: UUID
        init(_ url: URL) throws {
            guard url.isFileURL, url.path != "/", url.host?.isEmpty != false,
                  url.standardizedFileURL.path == url.path, url.resolvingSymlinksInPath().path == url.path,
                  try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else { throw Issue.unsafe }
            let fd = try Self.openRoot(url)
            defer { close(fd) }
            self.url = url; identity = try Identity(info(fd)); generation = UUID()
        }
        private static func openRoot(_ url: URL) throws -> Int32 {
            var fd = open("/", dirFlags)
            guard fd >= 0 else { throw Issue.io }
            for name in url.pathComponents.dropFirst() {
                guard name != "..", name != ".", !name.contains("\0") else { close(fd); throw Issue.unsafe }
                let next = openat(fd, name, dirFlags)
                close(fd)
                guard next >= 0 else { throw Issue.unsafe }
                fd = next
            }
            return fd
        }
        fileprivate func parent<T>(_ path: [String], _ body: (Int32, String) throws -> T) throws -> T {
            guard let leaf = path.last, path.count <= 32, path.allSatisfy(valid) else { throw Issue.unsafe }
            var fd = try Self.openRoot(url)
            defer { close(fd) }
            guard try Identity(info(fd)) == identity else { throw Issue.changed }
            for name in path.dropLast() {
                let next = openat(fd, name, dirFlags)
                guard next >= 0 else { throw Issue.unsafe }
                close(fd); fd = next
                guard try info(fd).st_dev == identity.volume else { throw Issue.unsafe }
            }
            return try body(fd, leaf)
        }
        fileprivate func withFile<T>(_ path: [String], _ body: (Int32, Item) throws -> T) throws -> T {
            try parent(path) { directory, name in
                let fd = openat(directory, name, readFlags)
                guard fd >= 0 else { throw Issue.unsafe }
                defer { close(fd) }
                let s = try regular(fd)
                guard s.st_dev == identity.volume else { throw Issue.unsafe }
                return try body(fd, Item(path, s))
            }
        }
        func inspect(_ path: [String]) throws -> Item { try withFile(path) { _, item in item } }

        /// Index at most two levels of real directories using the same anchor
        /// as writes. An incomplete scan must never imply a unique match.
        func folders(limit: Int = 4000) throws -> [[String]] {
            var result = [[String]](), visits = 0
            func scan(_ prefix: [String]) throws {
                try parent(prefix + ["index"]) { fd, _ in
                    let copy = dup(fd)
                    guard copy >= 0 else { throw Issue.io }
                    guard let directory = fdopendir(copy) else { close(copy); throw Issue.io }
                    defer { closedir(directory) }
                    while true {
                        try Task.checkCancellation()
                        errno = 0
                        guard let entry = readdir(directory) else {
                            if errno != 0 { throw Issue.io }
                            break
                        }
                        let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                            String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                        }
                        guard valid(name) else { continue }
                        visits += 1
                        guard visits <= 50_000 else { throw Issue.quota }
                        var s = stat()
                        guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else { throw Issue.changed }
                        guard s.st_mode & S_IFMT == S_IFDIR, s.st_dev == identity.volume else { continue }
                        guard result.count < limit else { throw Issue.quota }
                        result.append(prefix + [name])
                        if prefix.isEmpty { try scan([name]) }
                    }
                }
            }
            try scan([])
            return result.sorted { $0.lexicographicallyPrecedes($1) }
        }
    }

    let source, destination: Root
    let quota: Int64
    init(source: Root, destination: Root, quota: Int64) throws {
        guard source.identity != destination.identity else { throw Issue.overlap }
        for (root, other) in [(source, destination), (destination, source)] {
            var ancestor = root.url.deletingLastPathComponent()
            while ancestor.path != "/" {
                var attributes = stat()
                guard lstat(ancestor.path, &attributes) == 0 else { throw Issue.unsafe }
                guard Identity(attributes) != other.identity else { throw Issue.overlap }
                let parent = ancestor.deletingLastPathComponent()
                guard parent.path != ancestor.path else { throw Issue.unsafe }
                ancestor = parent
            }
        }
        guard quota > 0 else { throw Issue.quota }
        self.source = source; self.destination = destination; self.quota = quota
    }

    private func transfer(_ input: Int32, to output: Int32? = nil, bytes: Int64, authorized: () -> Bool) throws -> String {
        var hash = SHA256(), total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            try Task.checkCancellation()
            guard authorized() else { throw Issue.revoked }
            let n = buffer.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw Issue.io }
            if n == 0 { break }
            total += Int64(n)
            guard total <= bytes else { throw Issue.changed }
            try buffer.withUnsafeBytes { raw in
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw[..<n]))
                if let output {
                    var offset = 0
                    while offset < n {
                        let written = Darwin.write(output, raw.baseAddress!.advanced(by: offset), n - offset)
                        if written < 0 && errno == EINTR { continue }
                        guard written > 0 else { throw Issue.io }
                        offset += written
                    }
                }
            }
        }
        guard total == bytes else { throw Issue.changed }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func copy(_ item: Item, to path: [String], authorized: () -> Bool) throws -> Receipt {
        guard authorized() else { throw Issue.revoked }
        guard item.bytes > 0, item.bytes <= quota else { throw Issue.quota }
        return try source.withFile(item.path) { input, actual in
            guard item == actual else { throw Issue.changed }
            return try destination.parent(path) { directory, name in
                let parentID = try Identity(Self.info(directory))
                let existing = openat(directory, name, Self.readFlags)
                if existing >= 0 {
                    defer { close(existing) }
                    let prior = try Item(path, Self.regular(existing))
                    guard prior.bytes == item.bytes else { throw Issue.conflict }
                    let hash = try transfer(input, bytes: item.bytes, authorized: authorized)
                    guard try transfer(existing, bytes: item.bytes, authorized: authorized) == hash else { throw Issue.conflict }
                    guard try destination.inspect(path) == prior, try source.inspect(item.path) == item else { throw Issue.changed }
                    return Receipt(digest: hash, existing: true)
                }
                guard errno == ENOENT else { throw Issue.unsafe }
                var fs = statfs()
                guard fstatfs(directory, &fs) == 0, fs.f_bsize > 0,
                      UInt64(fs.f_bavail) > (UInt64(item.bytes) + 256 * 1024 * 1024) / UInt64(fs.f_bsize) else { throw Issue.quota }
                let temp = ".mt-archive-" + UUID().uuidString
                let output = openat(directory, temp, O_CREAT | O_RDWR | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard output >= 0 else { throw Issue.io }
                var published = false
                defer {
                    if !published {
                        var named = stat(), held = stat()
                        if fstatat(directory, temp, &named, AT_SYMLINK_NOFOLLOW) == 0,
                           fstat(output, &held) == 0, Identity(named) == Identity(held) { _ = unlinkat(directory, temp, 0) }
                    }
                    close(output)
                }
                let digest = try transfer(input, to: output, bytes: item.bytes, authorized: authorized)
                guard fsync(output) == 0, lseek(output, 0, SEEK_SET) == 0 else { throw Issue.io }
                guard try transfer(output, bytes: item.bytes, authorized: authorized) == digest else { throw Issue.verification }
                let staged = try Self.regular(output)
                var named = stat()
                guard try source.inspect(item.path) == item,
                      try destination.parent(path, { fd, _ in try Identity(Self.info(fd)) }) == parentID,
                      fstatat(directory, temp, &named, AT_SYMLINK_NOFOLLOW) == 0,
                      Identity(named) == Identity(staged) else { throw Issue.changed }
                try Task.checkCancellation()
                guard authorized() else { throw Issue.revoked }
                guard renameatx_np(directory, temp, directory, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw errno == EEXIST ? Issue.conflict : Issue.io
                }
                published = true
                do {
                    return try destination.withFile(path) { fd, result in
                        guard result.identity == Identity(staged), result.bytes == item.bytes,
                              try transfer(fd, bytes: item.bytes, authorized: authorized) == digest,
                              try destination.inspect(path) == result, try source.inspect(item.path) == item else { throw Issue.uncertain }
                        return Receipt(digest: digest, existing: false)
                    }
                } catch { throw Issue.uncertain }
            }
        }
    }
}
