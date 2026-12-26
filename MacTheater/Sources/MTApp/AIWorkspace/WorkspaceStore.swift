// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import CryptoKit

/// Local text-only workspace capability (read/write/rename/recycle and root-scoped
/// deletion). Construct a new store for every grant, and compare generation in the
/// host's authorization hook.
struct WorkspaceStore: Sendable {
    enum Issue: Error, LocalizedError {
        case unsafe, changed, quota, revoked, busy, io, unsupported, unconfirmed, conflict
        var errorDescription: String? {
            switch self {
            case .unsafe: "工作区路径或文件类型不允许。"
            case .changed: "工作区或目标文件已变化，请重新授权或刷新。"
            case .quota: "工作区容量、文件大小、数量或层级超限。"
            case .revoked: "工作区授权已撤销。"
            case .busy: "工作区正在写入，请稍后重试。"
            case .io: "无法读写工作区，请检查权限与磁盘。"
            case .unsupported: "仅支持 UTF-8 纯文本和 Markdown 文件。"
            case .unconfirmed: "工作区提交结果待核对，未自动重试。"
            case .conflict: "目标已存在，未覆盖。"
            }
        }
    }
    private struct Identity: Equatable, Sendable {
        let device: Int32, inode: UInt64, birth: Int, nanos: Int
        init(_ s: stat) {
            device = s.st_dev; inode = s.st_ino
            birth = s.st_birthtimespec.tv_sec; nanos = s.st_birthtimespec.tv_nsec
        }
    }
    private struct Snapshot: Equatable {
        let id: Identity, size: Int64, modified: Int, nanos: Int, digest: SHA256.Digest
        init(_ s: stat, _ data: Data) {
            id = Identity(s); size = s.st_size
            modified = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
            digest = SHA256.hash(data: data)
        }
    }
    struct FileIdentity: Sendable, Equatable {
        let path: String, generation: UUID, digest: Data, bytes: Int64
    }
    struct TrashItem: Identifiable, Sendable, Equatable {
        let id: UUID, path: String, bytes: Int64, date: Date
        fileprivate let hidden: String, identity: FileIdentity
    }
    private struct Usage {
        var bytes: Int64 = 0
        var count = 0
        var visible: [String] = []
        var trashPaths: [[String]] = []
    }
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let single = 1 << 20, maxCount = 1024, depth = 16
    /// Default capacity for one store instance. A quota is an upper bound, never a reservation.
    static let defaultQuotaBytes: Int64 = 64 << 20
    static let minimumQuotaBytes: Int64 = 1 << 20
    static let maximumQuotaBytes: Int64 = 4 << 30
    private let root: URL
    private let identity: Identity
    /// Capacity of this store, counting every byte in the tree (including hidden
    /// versions and trash entries) exactly as `scan` does.
    let quotaBytes: Int64
    let generation = UUID()

    init(root: URL, quotaBytes: Int64 = WorkspaceStore.defaultQuotaBytes) throws {
        guard quotaBytes >= Self.minimumQuotaBytes, quotaBytes <= Self.maximumQuotaBytes else { throw Issue.quota }
        guard root.isFileURL, root.host?.isEmpty != false, root.path.hasPrefix("/"), root.path != "/", !root.path.contains("\0"),
              root.path != FileManager.default.homeDirectoryForCurrentUser.path,
              root.query == nil, root.fragment == nil, root.pathComponents.count > 1,
              root.pathComponents.dropFirst().allSatisfy({ !$0.hasPrefix(".") && !$0.lowercased().hasSuffix(".app") }),
              try root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else { throw Issue.unsafe }
        let fd = try Self.anchor(root)
        defer { close(fd) }
        let s = try Self.info(fd)
        guard s.st_uid == getuid(), s.st_mode & 0o022 == 0, s.st_flags & UInt32(UF_HIDDEN) == 0 else { throw Issue.unsafe }
        self.root = root; identity = Identity(s); self.quotaBytes = quotaBytes
    }
    private static func anchor(_ root: URL) throws -> Int32 {
        var fd = open("/", directoryFlags)
        guard fd >= 0 else { throw Issue.io }
        for name in root.pathComponents.dropFirst() {
            guard name != "..", name != ".", !name.contains("\0") else { close(fd); throw Issue.unsafe }
            let child = openat(fd, name, directoryFlags)
            close(fd)
            guard child >= 0 else { throw Issue.unsafe }
            fd = child
        }
        return fd
    }
    private static func info(_ fd: Int32) throws -> stat {
        var s = stat(); guard fstat(fd, &s) == 0 else { throw Issue.io }; return s
    }
    private func withRoot<T>(write: Bool = false, _ body: (Int32) throws -> T) throws -> T {
        try Task.checkCancellation()
        let fd = try Self.anchor(root)
        defer { close(fd) }
        let s = try Self.info(fd)
        guard Identity(s) == identity, s.st_uid == getuid(), s.st_mode & 0o022 == 0,
              s.st_flags & UInt32(UF_HIDDEN) == 0 else { throw Issue.changed }
        if write && flock(fd, LOCK_EX | LOCK_NB) != 0 { throw Issue.busy }
        return try body(fd)
    }
    private static func allowed(_ part: String, folder: Bool) -> Bool {
        guard !part.isEmpty, part.utf8.count <= 190, part.first != ".",
              part == part.trimmingCharacters(in: .whitespacesAndNewlines),
              !part.contains("\\"), !part.contains(":"), !part.contains("/"),
              part.rangeOfCharacter(from: .controlCharacters) == nil,
              !part.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) else { return false }
        let ext = (part as NSString).pathExtension.lowercased()
        return folder ? ext.isEmpty : ["txt", "md"].contains(ext)
    }
    private enum Leaf { case file, folder, either }
    private static func parse(_ path: String, leaf: Leaf = .file) throws -> [String] {
        guard path.utf8.count <= 3072 else { throw Issue.quota }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.count <= depth else { throw Issue.quota }
        for (i, part) in parts.enumerated() {
            let last = i == parts.count - 1
            let ok: Bool
            if last && leaf == .either {
                ok = allowed(part, folder: true) || allowed(part, folder: false)
            } else {
                ok = allowed(part, folder: leaf == .folder || !last)
            }
            guard ok else { throw Issue.unsafe }
        }
        return parts
    }
    private func checkDirectory(_ fd: Int32) throws {
        let s = try Self.info(fd)
        guard s.st_dev == identity.device, s.st_uid == getuid(), s.st_mode & 0o022 == 0,
              s.st_flags & UInt32(UF_HIDDEN) == 0 else { throw Issue.unsafe }
    }
    private func withDirectory<T>(_ fd: Int32, _ names: ArraySlice<String>, _ body: (Int32) throws -> T) throws -> T {
        guard let name = names.first else { return try body(fd) }
        let child = openat(fd, name, Self.directoryFlags)
        guard child >= 0 else { throw Issue.unsafe }
        defer { close(child) }
        try checkDirectory(child)
        return try withDirectory(child, names.dropFirst(), body)
    }
    private func validateParent(_ parent: Int32, _ names: ArraySlice<String>) throws {
        try withRoot { fd in
            try withDirectory(fd, names) { fresh in
                guard try Identity(Self.info(fresh)) == Identity(Self.info(parent)) else { throw Issue.changed }
            }
        }
    }
    private func legalFile(_ s: stat) -> Bool {
        s.st_mode & S_IFMT == S_IFREG && s.st_dev == identity.device && s.st_uid == getuid() &&
        s.st_nlink == 1 && s.st_mode & 0o7133 == 0 && s.st_size >= 0 && s.st_size <= Self.single && s.st_flags & UInt32(UF_HIDDEN) == 0
    }
    private func scan(_ fd: Int32, prefix: [String], usage: inout Usage) throws {
        let copy = dup(fd)
        guard copy >= 0 else { throw Issue.io }
        guard let stream = fdopendir(copy) else { close(copy); throw Issue.io }
        defer { closedir(stream) }
        while true {
            try Task.checkCancellation(); errno = 0
            guard let row = readdir(stream) else {
                if errno != 0 { throw Issue.io }; break
            }
            let length = Int(row.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &row.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }) else { throw Issue.unsafe }
            if name == "." || name == ".." { continue }
            usage.count += 1
            guard usage.count <= Self.maxCount else { throw Issue.quota }
            var s = stat()
            guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else { throw Issue.changed }
            if s.st_mode & S_IFMT == S_IFDIR {
                guard Self.allowed(name, folder: true), prefix.count + 1 < Self.depth else { continue }
                try withDirectory(fd, [name]) { try scan($0, prefix: prefix + [name], usage: &usage) }
            } else if s.st_mode & S_IFMT == S_IFREG {
                guard s.st_size >= 0, s.st_size <= quotaBytes - usage.bytes else { throw Issue.quota }
                usage.bytes += s.st_size
                if legalFile(s), Self.allowed(name, folder: false) { usage.visible.append((prefix + [name]).joined(separator: "/")) }
                if legalFile(s), name.hasPrefix(".mt-trash-") { usage.trashPaths.append(prefix + [name]) }
            }
        }
    }
    func list() throws -> [String] {
        try withRoot { fd in
            var usage = Usage(); try scan(fd, prefix: [], usage: &usage)
            return usage.visible.sorted()
        }
    }
    private static func validateText(_ text: String) throws {
        guard text.utf8.count <= single else { throw Issue.quota }
        guard !text.contains("\0"), !text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))).hasPrefix("#!") else { throw Issue.unsupported }
    }
    private func snapshot(_ parent: Int32, _ name: String) throws -> (Snapshot, String)? {
        var s = stat()
        guard fstatat(parent, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }; throw Issue.io
        }
        guard legalFile(s) else { throw Issue.unsafe }
        let fd = openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Issue.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let opened = try Self.info(fd)
        guard legalFile(opened), Identity(s) == Identity(opened) else { throw Issue.changed }
        let data = try handle.read(upToCount: Self.single + 1) ?? Data()
        let end = try Self.info(fd)
        guard legalFile(end), data.count == end.st_size, Snapshot(opened, data) == Snapshot(end, data) else { throw Issue.changed }
        guard let text = String(data: data, encoding: .utf8) else { throw Issue.unsupported }
        try Self.validateText(text)
        return (Snapshot(end, data), text)
    }
    func read(_ path: String) throws -> String {
        let parts = try Self.parse(path)
        return try withRoot { fd in
            try withDirectory(fd, parts.dropLast()) { parent in
                guard let (_, text) = try snapshot(parent, parts.last!) else { throw Issue.changed }
                try validateParent(parent, parts.dropLast()); return text
            }
        }
    }
    func createDirectory(_ path: String) throws { try createDirectory(path, authorized: { true }) }
    func createDirectory(_ path: String, authorized: () -> Bool) throws {
        let parts = try Self.parse(path, leaf: .folder)
        guard parts.count < Self.depth else { throw Issue.quota }
        try withRoot(write: true) { fd in
            var usage = Usage(); try scan(fd, prefix: [], usage: &usage)
            for i in parts.indices {
                try withDirectory(fd, parts.prefix(i)) { parent in
                    try Task.checkCancellation(); guard authorized() else { throw Issue.revoked }
                    try validateParent(parent, parts.prefix(i))
                    var s = stat()
                    if fstatat(parent, parts[i], &s, AT_SYMLINK_NOFOLLOW) != 0 {
                        guard errno == ENOENT else { throw Issue.io }
                        guard usage.count + parts.count - i <= Self.maxCount else { throw Issue.quota }
                        guard mkdirat(parent, parts[i], 0o700) == 0 else { throw Issue.io }
                        usage.count += 1
                    }
                    try withDirectory(parent, [parts[i]]) { _ in () }
                }
            }
        }
    }
    func write(_ text: String, to path: String, authorized: () -> Bool) throws {
        try publish(text, to: path, copying: nil, authorized: authorized)
    }

    // MARK: - Root-scoped deletion

    private struct DeleteTally { var files = 0; var directories = 0; var versions = 0; var bytes: Int64 = 0 }

    /// Result of a completed `delete`. Counts and bytes were measured before unlinking.
    struct Deletion: Sendable, Equatable {
        let path: String
        let files: Int
        let directories: Int
        let bytes: Int64
        let versions: Int
        var summary: String {
            var text = directories > 0
                ? "已删除目录 \(path)：\(files) 个文件、\(directories) 个目录，共 \(bytes) 字节"
                : "已删除 \(path)：\(files) 个文件，共 \(bytes) 字节"
            if versions > 0 { text += "（其中 \(versions) 个隐藏旧版本）" }
            return text
        }
    }
    private static func lstat(_ parent: Int32, _ name: String) throws -> stat? {
        var s = stat()
        guard fstatat(parent, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw Issue.io
        }
        return s
    }
    private static func names(in fd: Int32) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0 else { throw Issue.io }
        guard let stream = fdopendir(copy) else { close(copy); throw Issue.io }
        defer { closedir(stream) }
        // `dup` shares the directory offset, and deletion lists the same directory twice
        // (validate, then remove); rewind so the second listing sees every entry again.
        rewinddir(stream)
        var names: [String] = []
        while true {
            try Task.checkCancellation(); errno = 0
            guard let row = readdir(stream) else {
                if errno != 0 { throw Issue.io }
                break
            }
            let length = Int(row.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &row.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }) else { throw Issue.unsafe }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        return names
    }
    /// Deletion never opens a file. Refuse links (nlink != 1), special files, other
    /// owners, and executable/set-id/group-writable entries. Size is not bounded here:
    /// unlinking needs no read, and a full workspace must still be deletable.
    private func deletableFile(_ s: stat) -> Bool {
        s.st_mode & S_IFMT == S_IFREG && s.st_dev == identity.device && s.st_uid == getuid() &&
        s.st_nlink == 1 && s.st_mode & 0o7133 == 0 && s.st_size >= 0
    }
    private func openChildDirectory(_ parent: Int32, _ name: String, expecting: stat) throws -> Int32 {
        let child = openat(parent, name, Self.directoryFlags)
        guard child >= 0 else { throw Issue.unsafe }
        do {
            try checkDirectory(child)
            guard try Identity(Self.info(child)) == Identity(expecting) else { throw Issue.changed }
            return child
        } catch { close(child); throw error }
    }
    private func versionNames(_ parent: Int32, path: String) throws -> [String] {
        let stem = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let prefix = ".mt-version-\(stem)-"
        return try Self.names(in: parent).filter {
            $0.hasPrefix(prefix) && $0.hasSuffix(".txt") &&
            UUID(uuidString: String($0.dropFirst(prefix.count).dropLast(4))) != nil
        }.sorted()
    }
    /// Validate the whole subtree before the mutating pass, so an unexpected entry
    /// (link, hard link, executable, special file) refuses the deletion up front.
    private func validateDeletionTree(_ fd: Int32, authorized: () -> Bool) throws {
        for name in try Self.names(in: fd) {
            try Task.checkCancellation()
            guard authorized() else { throw Issue.revoked }
            guard let s = try Self.lstat(fd, name) else { throw Issue.changed }
            switch s.st_mode & S_IFMT {
            case S_IFDIR:
                let child = try openChildDirectory(fd, name, expecting: s)
                defer { close(child) }
                try validateDeletionTree(child, authorized: authorized)
            case S_IFREG:
                guard deletableFile(s) else { throw Issue.unsafe }
            default:
                throw Issue.unsafe
            }
        }
    }
    private func removeDeletionTree(_ fd: Int32, tally: inout DeleteTally, authorized: () -> Bool) throws {
        for name in try Self.names(in: fd) {
            try Task.checkCancellation()
            guard authorized() else { throw Issue.revoked }
            guard let s = try Self.lstat(fd, name) else { throw Issue.changed }
            switch s.st_mode & S_IFMT {
            case S_IFDIR:
                let child = try openChildDirectory(fd, name, expecting: s)
                defer { close(child) }
                try removeDeletionTree(child, tally: &tally, authorized: authorized)
                try Task.checkCancellation()
                guard authorized() else { throw Issue.revoked }
                guard let now = try Self.lstat(fd, name), now.st_mode & S_IFMT == S_IFDIR,
                      Identity(now) == Identity(s) else { throw Issue.changed }
                guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else { throw errno == ENOTEMPTY ? Issue.changed : Issue.io }
                tally.directories += 1
            case S_IFREG:
                guard deletableFile(s) else { throw Issue.unsafe }
                guard authorized() else { throw Issue.revoked }
                guard let now = try Self.lstat(fd, name), now.st_mode & S_IFMT == S_IFREG,
                      Identity(now) == Identity(s) else { throw Issue.changed }
                guard unlinkat(fd, name, 0) == 0 else { throw Issue.io }
                tally.files += 1; tally.bytes += Int64(s.st_size)
                if name.hasPrefix(".mt-version-") { tally.versions += 1 }
            default:
                throw Issue.unsafe
            }
        }
    }
    /// Permanently deletes a file, an empty directory, or a non-empty directory tree
    /// inside this root. Every component is walked through opened directory fds with
    /// O_NOFOLLOW and the root identity is re-checked; symlinks are never followed and
    /// are refused (as are hard links, executables, special files and foreign owners).
    /// Deleting a file also removes its hidden `.mt-version-<path hash>-*.txt` backups;
    /// deleting a directory removes every entry below it (hidden versions and trash
    /// entries included). The root itself can never be named. Recursive deletion is
    /// not atomic: revocation, cancellation, or a tree changed mid-way can leave a
    /// partially removed directory and is reported as an error.
    @discardableResult
    func delete(_ path: String, authorized: () -> Bool) throws -> Deletion {
        let parts = try Self.parse(path, leaf: .either), leaf = parts.last!
        var tally = DeleteTally()
        try withRoot(write: true) { root in
            guard authorized() else { throw Issue.revoked }
            try withDirectory(root, parts.dropLast()) { parent in
                try Task.checkCancellation()
                try validateParent(parent, parts.dropLast())
                guard let first = try Self.lstat(parent, leaf) else { throw Issue.changed }
                guard authorized() else { throw Issue.revoked }
                switch first.st_mode & S_IFMT {
                case S_IFDIR:
                    let dir = try openChildDirectory(parent, leaf, expecting: first)
                    defer { close(dir) }
                    try validateDeletionTree(dir, authorized: authorized)
                    try removeDeletionTree(dir, tally: &tally, authorized: authorized)
                    try Task.checkCancellation()
                    guard authorized() else { throw Issue.revoked }
                    try validateParent(parent, parts.dropLast())
                    guard let now = try Self.lstat(parent, leaf), now.st_mode & S_IFMT == S_IFDIR,
                          Identity(now) == Identity(first) else { throw Issue.changed }
                    guard unlinkat(parent, leaf, AT_REMOVEDIR) == 0 else { throw errno == ENOTEMPTY ? Issue.changed : Issue.io }
                    tally.directories += 1
                case S_IFREG:
                    guard deletableFile(first) else { throw Issue.unsafe }
                    let versions = try versionNames(parent, path: path)
                    for name in versions {
                        guard let s = try Self.lstat(parent, name) else { throw Issue.changed }
                        guard deletableFile(s) else { throw Issue.unsafe }
                    }
                    for name in versions {
                        try Task.checkCancellation()
                        guard authorized() else { throw Issue.revoked }
                        try validateParent(parent, parts.dropLast())
                        guard let s = try Self.lstat(parent, name), deletableFile(s) else { throw Issue.changed }
                        guard unlinkat(parent, name, 0) == 0 else { throw Issue.io }
                        tally.files += 1; tally.bytes += Int64(s.st_size); tally.versions += 1
                    }
                    try Task.checkCancellation()
                    guard authorized() else { throw Issue.revoked }
                    try validateParent(parent, parts.dropLast())
                    guard let now = try Self.lstat(parent, leaf), now.st_mode & S_IFMT == S_IFREG,
                          Identity(now) == Identity(first), deletableFile(now) else { throw Issue.changed }
                    guard unlinkat(parent, leaf, 0) == 0 else { throw Issue.io }
                    tally.files += 1; tally.bytes += Int64(first.st_size)
                default:
                    throw Issue.unsafe
                }
            }
        }
        return Deletion(path: path, files: tally.files, directories: tally.directories, bytes: tally.bytes, versions: tally.versions)
    }

    private func publish(_ text: String, to path: String, copying source: FileIdentity?, authorized: () -> Bool) throws {
        let parts = try Self.parse(path), leaf = parts.last!
        try Self.validateText(text)
        guard authorized() else { throw Issue.revoked }
        let data = Data(text.utf8)
        try withRoot(write: true) { fd in
            var usage = Usage(); try scan(fd, prefix: [], usage: &usage)
            guard usage.count < Self.maxCount, data.count <= quotaBytes - usage.bytes else { throw Issue.quota }
            var fs = statfs()
            guard fstatfs(fd, &fs) == 0, fs.f_bsize > 0,
                  UInt64(fs.f_bavail) > UInt64(data.count + (256 << 20)) / UInt64(fs.f_bsize) else { throw Issue.quota }
            try withDirectory(fd, parts.dropLast()) { parent in
                let old = try snapshot(parent, leaf)?.0
                if source != nil && old != nil { throw Issue.conflict }
                // On replacement the same hidden name becomes the old file. No
                // separate delete/overwrite operation can lose the prior bytes.
                let stem = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
                let temp = ".mt-version-\(stem)-\(UUID().uuidString).txt"
                let staged = openat(parent, temp, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard staged >= 0 else { throw Issue.io }
                let output = FileHandle(fileDescriptor: staged, closeOnDealloc: true)
                var committed = false
                defer {
                    var actual = stat(), held = stat()
                    if !committed, fstat(staged, &held) == 0, fstatat(parent, temp, &actual, AT_SYMLINK_NOFOLLOW) == 0,
                       Identity(held) == Identity(actual), actual.st_nlink == 1 { _ = unlinkat(parent, temp, 0) }
                    try? output.close()
                }
                try output.write(contentsOf: data); try output.synchronize()
                try Task.checkCancellation(); guard authorized() else { throw Issue.revoked }
                try validateParent(parent, parts.dropLast())
                let prepared = try Self.info(staged)
                guard let candidate = try snapshot(parent, temp)?.0, candidate.id == Identity(prepared),
                      candidate.digest == SHA256.hash(data: data) else { throw Issue.changed }
                try Task.checkCancellation(); guard authorized() else { throw Issue.revoked }
                try validateParent(parent, parts.dropLast())
                guard try snapshot(parent, leaf)?.0 == old else { throw Issue.changed }
                if let source, try identify(source.path) != source { throw Issue.changed }
                try Task.checkCancellation()
                let flag = old == nil ? RENAME_EXCL : RENAME_SWAP
                guard renameatx_np(parent, temp, parent, leaf, UInt32(flag)) == 0 else { throw Issue.changed }
                committed = true
                do {
                    try validateParent(parent, parts.dropLast())
                    guard try snapshot(parent, leaf)?.0 == candidate, try snapshot(parent, temp)?.0 == old else { throw Issue.unconfirmed }
                } catch { throw Issue.unconfirmed }
            }
        }
    }

    /// Identity includes change time so a recycle/restore round trip invalidates
    /// old approvals even when inode, bytes and modification time did not change.
    private func bound(_ snapshot: Snapshot, parent: Int32, leaf: String, path: String) throws -> FileIdentity {
        var named = stat()
        guard fstatat(parent, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0, legalFile(named),
              Identity(named) == snapshot.id, named.st_size == snapshot.size,
              named.st_mtimespec.tv_sec == snapshot.modified, named.st_mtimespec.tv_nsec == snapshot.nanos else { throw Issue.changed }
        let key = [generation.uuidString, path, String(snapshot.id.device), String(snapshot.id.inode),
                   String(snapshot.id.birth), String(snapshot.id.nanos), String(snapshot.size), String(snapshot.modified),
                   String(snapshot.nanos), String(named.st_ctimespec.tv_sec), String(named.st_ctimespec.tv_nsec)]
        var hash = SHA256()
        hash.update(data: Data(key.joined(separator: "\0").utf8))
        hash.update(data: Data(snapshot.digest))
        return FileIdentity(path: path, generation: generation, digest: Data(hash.finalize()), bytes: snapshot.size)
    }

    func identify(_ path: String) throws -> FileIdentity {
        let parts = try Self.parse(path), leaf = parts.last!
        return try withRoot { fd in
            try withDirectory(fd, parts.dropLast()) { parent in
                guard let old = try snapshot(parent, leaf)?.0 else { throw Issue.changed }
                try validateParent(parent, parts.dropLast())
                return try bound(old, parent: parent, leaf: leaf, path: path)
            }
        }
    }

    func copy(_ source: FileIdentity, to path: String, authorized: () -> Bool) throws {
        guard authorized(), source.generation == generation else { throw Issue.revoked }
        let parts = try Self.parse(source.path), leaf = parts.last!
        let text = try withRoot { fd in
            try withDirectory(fd, parts.dropLast()) { parent in
                guard let (old, value) = try snapshot(parent, leaf),
                      try bound(old, parent: parent, leaf: leaf, path: source.path) == source else { throw Issue.changed }
                try validateParent(parent, parts.dropLast())
                return value
            }
        }
        try publish(text, to: path, copying: source, authorized: authorized)
    }

    /// The hidden trash entry is in the same parent, preserving original bytes,
    /// identity and metadata in one atomic rename. No manifest can get out of sync.
    private func relocate(_ source: FileIdentity, from: [String], to: [String], authorized: () -> Bool) throws -> FileIdentity {
        guard authorized(), source.generation == generation else { throw Issue.revoked }
        let leaf = from.last!, target = to.last!, targetPath = to.joined(separator: "/")
        return try withRoot(write: true) { root in
            try withDirectory(root, from.dropLast()) { origin in
                try withDirectory(root, to.dropLast()) { destination in
                    guard let old = try snapshot(origin, leaf)?.0,
                          try bound(old, parent: origin, leaf: leaf, path: from.joined(separator: "/")) == source else { throw Issue.changed }
                    try Task.checkCancellation()
                    guard authorized() else { throw Issue.revoked }
                    try validateParent(origin, from.dropLast()); try validateParent(destination, to.dropLast())
                    guard try snapshot(origin, leaf)?.0 == old,
                          try bound(old, parent: origin, leaf: leaf, path: source.path) == source else { throw Issue.changed }
                    try Task.checkCancellation()
                    guard renameatx_np(origin, leaf, destination, target, UInt32(RENAME_EXCL)) == 0 else {
                        throw errno == EEXIST ? Issue.conflict : Issue.io
                    }
                    do {
                        try validateParent(destination, to.dropLast())
                        guard try snapshot(destination, target)?.0 == old else { throw Issue.unconfirmed }
                        return try bound(old, parent: destination, leaf: target, path: targetPath)
                    } catch { throw Issue.unconfirmed }
                }
            }
        }
    }

    func rename(_ source: FileIdentity, to path: String, authorized: () -> Bool) throws {
        _ = try relocate(source, from: Self.parse(source.path), to: Self.parse(path), authorized: authorized)
    }

    @discardableResult func recycle(_ source: FileIdentity, authorized: () -> Bool) throws -> TrashItem {
        let parts = try Self.parse(source.path), id = UUID(), seconds = Int(Date().timeIntervalSince1970)
        let hidden = ".mt-trash-\(id.uuidString)-\(seconds)-\(parts.last!)"
        let target = Array(parts.dropLast()) + [hidden]
        let moved = try relocate(source, from: parts, to: target, authorized: authorized)
        return TrashItem(id: id, path: source.path, bytes: moved.bytes, date: Date(timeIntervalSince1970: Double(seconds)),
                         hidden: hidden, identity: moved)
    }

    func trash() throws -> [TrashItem] {
        try withRoot { root in
            var usage = Usage(), items: [TrashItem] = []
            try scan(root, prefix: [], usage: &usage)
            for parts in usage.trashPaths {
                try Task.checkCancellation()
                let hidden = parts.last!, encoded = hidden.dropFirst(".mt-trash-".count)
                guard let id = UUID(uuidString: String(encoded.prefix(36))), encoded.dropFirst(36).first == "-" else { continue }
                let fields = encoded.dropFirst(37).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2, let seconds = Int(fields[0]), seconds > 0,
                      Self.allowed(String(fields[1]), folder: false) else { continue }
                let path = (Array(parts.dropLast()) + [String(fields[1])]).joined(separator: "/")
                try withDirectory(root, parts.dropLast()) { parent in
                    guard let old = try snapshot(parent, hidden)?.0 else { throw Issue.changed }
                    let identity = try bound(old, parent: parent, leaf: hidden, path: parts.joined(separator: "/"))
                    items.append(TrashItem(id: id, path: path, bytes: old.size, date: Date(timeIntervalSince1970: Double(seconds)),
                                           hidden: hidden, identity: identity))
                }
            }
            return items.sorted { $0.date > $1.date }
        }
    }

    func restore(_ item: TrashItem, authorized: () -> Bool) throws {
        let target = try Self.parse(item.path)
        let from = Array(target.dropLast()) + [item.hidden]
        _ = try relocate(item.identity, from: from, to: target, authorized: authorized)
    }
}
