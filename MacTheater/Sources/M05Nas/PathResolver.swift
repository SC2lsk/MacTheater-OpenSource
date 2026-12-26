// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import Darwin
import Dispatch
import Foundation

/// SMB filesystem calls can sleep inside the kernel. Keep the blocking workers
/// off Swift's cooperative executor and cap their number (including probes).
final class M05IOCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
}

private final class M05IORequest<T: Sendable>: @unchecked Sendable {
    let token = M05IOCancellation()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var finished = false

    func start(_ value: CheckedContinuation<T, any Error>) -> Bool {
        let accepted = lock.withLock {
            guard !finished else { return false }
            continuation = value
            return true
        }
        if !accepted { value.resume(throwing: CancellationError()) }
        return accepted
    }

    func finish(_ result: Result<T, any Error>) {
        let pending = lock.withLock {
            finished = true
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(with: result)
    }

    func cancel() {
        token.cancel()
        finish(.failure(CancellationError()))
    }
}

enum M05ReaderIO {
    enum Lane { case metadata, sampling }

    private static func queue(_ name: String, workers: Int) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = name
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = workers
        return queue
    }

    private static let metadata = queue("m05.metadata", workers: 4)
    private static let sampling = queue("m05.sampling", workers: 2)
    private static let metadataSlots = DispatchSemaphore(value: 16)
    private static let samplingSlots = DispatchSemaphore(value: 8)

    private static func tryAcquire(_ slots: DispatchSemaphore) -> Bool {
        slots.wait(timeout: .now()) == .success
    }

    static func run<T: Sendable>(
        _ lane: Lane, _ work: @escaping @Sendable (M05IOCancellation) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let request = M05IORequest<T>()
        let queue = lane == .metadata ? metadata : sampling
        let slots = lane == .metadata ? metadataSlots : samplingSlots
        guard tryAcquire(slots) else {
            throw MTError(code: .rateLimited, message: "NAS 读请求队列已满")
        }
        let result: T = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard request.start(continuation) else { slots.signal(); return }
                queue.addOperation {
                    defer { slots.signal() }
                    let token = request.token
                    request.finish(Result {
                        try token.check()
                        let result = try work(token)
                        try token.check()
                        return result
                    })
                }
            }
        } onCancel: { request.cancel() }
        try Task.checkCancellation()
        return result
    }
}

struct M05Metadata: Sendable {
    let name: String
    let size: Int64
    let mtimeSeconds: Int64
    let mtimeNanoseconds: Int64
    let isDir: Bool
    let inode: ino_t
    let ext: String

    init(_ name: String, _ info: Darwin.stat) {
        self.name = name
        size = info.st_size
        mtimeSeconds = Int64(info.st_mtimespec.tv_sec)
        mtimeNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        isDir = (info.st_mode & S_IFMT) == S_IFDIR
        inode = info.st_ino
        if !isDir, let dot = name.utf8.lastIndex(of: 0x2E), dot != name.utf8.startIndex {
            let suffix = name.utf8[name.utf8.index(after: dot)...]
            ext = String(decoding: suffix, as: UTF8.self).lowercased()
        } else {
            ext = ""
        }
    }
}

/// Exact UTF-8 component identity: Swift String equality folds canonically
/// equivalent Unicode, but an SMB server can expose both spellings.
struct M05ReaderKey: Hashable, Sendable {
    let generation: UUID
    let components: [Data]

    init(_ lease: M05MountLease, _ components: [String]) {
        generation = lease.generation
        self.components = components.map { Data($0.utf8) }
    }
}

enum M05PathResolver {
    struct Directory {
        let fd: Int32
        let device: dev_t
        let rootPath: String
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func validComponent(_ name: String) -> Bool {
        M05ShareConfiguration.validComponent(name)
            && !name.utf8.contains { $0 == 0 || $0 == 0x2F || $0 == 0x5C }
    }

    static func validate(_ components: [String]) throws {
        guard components.allSatisfy(validComponent) else { throw M05Failure.invalid }
    }

    static func failure(_ number: Int32) -> MTError {
        switch number {
        case ENOENT: M05Failure.missing
        case ENOTDIR, ELOOP, ENAMETOOLONG, EINVAL, EXDEV: M05Failure.invalid
        case EACCES, EPERM: M05Failure.credentials
        default: M05Failure.unmounted
        }
    }

    static func descriptorInfo(_ fd: Int32) throws -> Darwin.stat {
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0 else { throw failure(errno) }
        return info
    }

    static func itemInfo(_ directory: Directory, _ name: String) throws -> Darwin.stat {
        var info = Darwin.stat()
        guard fstatat(directory.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure(errno) }
        guard allowedItem(info, directory: directory) else { throw M05Failure.invalid }
        return info
    }

    static func listedItemInfo(_ directory: Directory, _ name: String) throws -> Darwin.stat? {
        var info = Darwin.stat()
        if fstatat(directory.fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            let code = errno
            // An entry may disappear between readdir and stat. Do not mistake
            // volume/network errors for a successfully scanned short directory.
            if code == ENOENT { return nil }
            throw failure(code)
        }
        return allowedItem(info, directory: directory) ? info : nil
    }

    private static func allowedItem(_ info: Darwin.stat, directory: Directory) -> Bool {
        let kind = info.st_mode & S_IFMT
        return info.st_dev == directory.device && (kind == S_IFDIR || kind == S_IFREG)
    }

    /// Open the trusted lease root, then walk only by single components. A
    /// symlink cannot be followed even when swapped into a path mid-walk.
    static func withDirectory<T>(
        _ lease: M05MountLease, _ components: [String], _ token: M05IOCancellation,
        _ action: (Directory) throws -> T
    ) throws -> T {
        try validate(components)
        try token.check()
        let root = lease.root
        guard root.isFileURL, root.path.hasPrefix("/"), validComponent(root.lastPathComponent) else {
            throw M05Failure.unmounted
        }
        // Resolve only filesystem aliases *above* the trusted lease (e.g. /var).
        // O_NOFOLLOW_ANY guards the entire resolved path during the actual open.
        let parent = root.deletingLastPathComponent().path
        guard let canonicalParent = realpath(parent, nil) else { throw M05Failure.unmounted }
        defer { free(canonicalParent) }
        guard let parentPath = String(validatingCString: canonicalParent) else { throw M05Failure.unmounted }
        let rootPath = append(root.lastPathComponent, to: parentPath)
        var fd = open(rootPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw M05Failure.unmounted }
        defer { close(fd) }
        let rootInfo = try descriptorInfo(fd)
        if let identity = lease.identity,
           rootInfo.st_dev != identity.device || rootInfo.st_ino != identity.inode {
            throw M05Failure.unmounted
        }
        let device = rootInfo.st_dev
        if let g = lease.directoryGuard, g.depth == 0, rootInfo.st_ino != g.inode { throw M05Failure.unmounted }
        for (index,name) in components.enumerated() {
            try token.check()
            let next = openat(fd, name, directoryFlags)
            guard next >= 0 else { throw failure(errno) }
            close(fd)
            fd = next
            let info = try descriptorInfo(fd)
            guard info.st_dev == device else { throw M05Failure.invalid }
            if let g = lease.directoryGuard, g.depth == index+1, info.st_ino != g.inode { throw M05Failure.unmounted }
        }
        return try action(Directory(fd: fd, device: device, rootPath: rootPath))
    }

    static func withReadableFile<T>(
        _ lease: M05MountLease, _ components: [String], _ token: M05IOCancellation,
        _ action: (Int32) throws -> T
    ) throws -> T {
        guard let name = components.last, validComponent(name) else { throw M05Failure.invalid }
        return try withDirectory(lease, Array(components.dropLast()), token) { directory in
            try token.check()
            let before = try itemInfo(directory, name)
            guard (before.st_mode & S_IFMT) == S_IFREG else { throw M05Failure.invalid }
            // Nonblocking prevents a concurrently substituted FIFO from hanging
            // the open; check the opened descriptor before doing any data reads.
            let file = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw failure(errno) }
            defer { close(file) }
            let info = try descriptorInfo(file)
            guard info.st_dev == directory.device, (info.st_mode & S_IFMT) == S_IFREG else {
                throw M05Failure.invalid
            }
            guard info.st_ino == before.st_ino else { throw M05Failure.conflict }
            return try action(file)
        }
    }

    static func stat(
        share: M05ShareConfiguration, lease: M05MountLease, components: [String]
    ) async throws -> MTBrowseEntry {
        try await M05ReaderIO.run(.metadata) { token in
            try validate(components)
            return try withDirectory(lease, Array(components.dropLast()), token) { directory in
                let name = components.last ?? share.share
                let leaf = components.last ?? "."
                let info = try itemInfo(directory, leaf)
                if let g = lease.directoryGuard, g.depth == components.count, info.st_ino != g.inode { throw M05Failure.unmounted }
                return try entry(
                    M05Metadata(name, info), share: share, directory: directory, components: components,
                    access: access(directory, leaf), readIdentity: MTReadIdentity(device: info.st_dev,
                        inode: info.st_ino, mountGeneration: lease.generation, authorizationGeneration: lease.authorizationGeneration)
                )
            }
        }
    }

    struct Access: Sendable {
        let readable: Bool
        let writable: Bool
    }

    static func access(_ directory: Directory, _ leaf: String) -> Access {
        let flags = AT_SYMLINK_NOFOLLOW | AT_EACCESS
        return Access(
            readable: faccessat(directory.fd, leaf, R_OK, flags) == 0,
            writable: faccessat(directory.fd, leaf, W_OK, flags) == 0
        )
    }

    /// An absolute path is a contract locator, not an open handle. This service's
    /// reads use withReadableFile rather than reopening this string. Callers must
    /// not keep the locator across mount generations or trust it as a capability.
    static func entry(
        _ metadata: M05Metadata, share: M05ShareConfiguration, directory: Directory,
        components: [String], access: Access, readIdentity: MTReadIdentity? = nil
    ) throws -> MTBrowseEntry {
        var uri = URLComponents()
        uri.scheme = "smb"
        uri.host = share.host
        uri.percentEncodedPath = "/" + ([share.share] + components).map(encodeComponent).joined(separator: "/")
        guard let path = uri.string else { throw M05Failure.invalid }
        let localPath = components.reduce(directory.rootPath) { append($1, to: $0) }
        return MTBrowseEntry(
            name: metadata.name, path: path, localPath: localPath, sizeBytes: metadata.size,
            mtime: Date(timeIntervalSince1970: Double(metadata.mtimeSeconds) + Double(metadata.mtimeNanoseconds) / 1e9),
            isDir: metadata.isDir, readable: access.readable, writable: access.writable, readIdentity: readIdentity
        )
    }

    private static func append(_ component: String, to path: String) -> String {
        path == "/" ? "/" + component : path + "/" + component
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func encodeComponent(_ name: String) -> String {
        // Encoding arbitrary valid Unicode with this ASCII-only allowlist cannot fail.
        name.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}
