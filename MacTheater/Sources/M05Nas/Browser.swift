// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import Darwin
import Foundation

enum M05BrowseSort: String, Sendable {
    case name, mtime, size, type

    // With no direction parameter the four orderings are ascending; type groups
    // directories first, then files by case-insensitive filename extension.
    func precedes(_ lhs: M05Metadata, _ rhs: M05Metadata) -> Bool {
        switch self {
        case .name: break
        case .mtime:
            if lhs.mtimeSeconds != rhs.mtimeSeconds { return lhs.mtimeSeconds < rhs.mtimeSeconds }
            if lhs.mtimeNanoseconds != rhs.mtimeNanoseconds { return lhs.mtimeNanoseconds < rhs.mtimeNanoseconds }
        case .size:
            if lhs.size != rhs.size { return lhs.size < rhs.size }
        case .type:
            if lhs.isDir != rhs.isDir { return lhs.isDir }
            if lhs.ext != rhs.ext { return lhs.ext < rhs.ext }
        }
        return Self.nameBefore(lhs.name, rhs.name)
    }

    static func nameBefore(_ lhs: String, _ rhs: String) -> Bool {
        if lhs != rhs { return lhs < rhs }
        return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }
}

final class M05Browser: @unchecked Sendable {
    static let pageSize = 200
    private static let snapshotRows = 8_000 // 40 pages of metadata, no absolute paths
    private static let ttl: Duration = .seconds(60)

    private struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let seconds: time_t
        let nanoseconds: Int
        let changeSeconds: time_t
        let changeNanoseconds: Int

        init(_ info: Darwin.stat) {
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private final class AccessCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Data: M05PathResolver.Access] = [:]

        func resolve(_ directory: M05PathResolver.Directory, _ name: String) -> M05PathResolver.Access {
            let key = Data(name.utf8)
            if let cached = lock.withLock({ entries[key] }) { return cached }
            let access = M05PathResolver.access(directory, name)
            lock.withLock {
                if entries.count < M05Browser.snapshotRows { entries[key] = access }
            }
            return access
        }
    }

    // Directory-local bounded ordering. Keep only the most recently requested
    // metadata ordering; consecutive pages neither re-sort nor copy the full array.
    private final class OrderedRows: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [M05Metadata]
        private var order: M05BrowseSort?
        init(_ rows: [M05Metadata]) { self.rows = rows }
        func page(_ sort: M05BrowseSort, offset: Int) -> [M05Metadata] {
            lock.withLock {
                guard offset < rows.count else { return [] }
                if order != sort { rows.sort(by: sort.precedes); order = sort }
                return Array(rows[offset..<min(rows.count, offset + M05Browser.pageSize)])
            }
        }
    }

    private struct Hint: Sendable {
        let name: String
        let inode: ino_t
        let kind: UInt8
    }

    // readdir hints are not trusted metadata. Extend a dense index of verified
    // rows in name order so excluded entries never consume a page slot (even
    // when the first request is for a later page). Each returned row is checked
    // with the original nofollow/same-device check in the current call.
    private final class NameIndex: @unchecked Sendable {
        private let hints: [Hint]
        private let lock = NSLock()
        private var cursor = 0
        private var verified: [M05Metadata] = []
        init(_ hints: [Hint]) {
            self.hints = hints.sorted { M05BrowseSort.nameBefore($0.name, $1.name) }
        }
        func page(in directory: M05PathResolver.Directory, offset: Int, token: M05IOCancellation) throws -> [M05Metadata] {
            try lock.withLock {
                let oldCount = verified.count, end = offset + M05Browser.pageSize
                while cursor < hints.count && verified.count < end {
                    try token.check()
                    let hint = hints[cursor]
                    if M05PathResolver.validComponent(hint.name),
                       let info = try M05PathResolver.listedItemInfo(directory, hint.name) {
                        let isDir = (info.st_mode & S_IFMT) == S_IFDIR
                        guard (hint.inode == 0 || info.st_ino == hint.inode),
                              hint.kind == DT_UNKNOWN || (hint.kind == DT_DIR) == isDir else {
                            throw StaleSnapshot()
                        }
                        verified.append(M05Metadata(hint.name, info))
                    }
                    cursor += 1
                }
                guard offset < verified.count else { return [] }
                let last = min(end, verified.count)
                if offset < min(oldCount, last) {
                    for i in offset..<min(oldCount, last) {
                        try token.check()
                        try M05Browser.revalidate(verified[i], in: directory)
                    }
                }
                return Array(verified[offset..<last])
            }
        }
    }

    private enum Contents: Sendable {
        case names(NameIndex)
        case complete(OrderedRows)
        case oversized
    }

    private struct Snapshot: Sendable {
        let stamp: Stamp
        let contents: Contents
        let access: AccessCache
        let expires: ContinuousClock.Instant
        let epoch: UUID
    }

    private let lock = NSLock()
    private var cache: [M05ReaderKey: Snapshot] = [:]
    private var epoch = UUID()

    // Outstanding reads can still finish after a purge, but cannot put back
    // metadata from a generation that was invalidated during their work.
    func purge(generation: UUID? = nil) {
        lock.withLock {
            epoch = UUID()
            if let generation { cache = cache.filter { $0.key.generation != generation } }
            else { cache.removeAll() }
        }
    }

    func browse(
        share: M05ShareConfiguration, lease: M05MountLease, components: [String], sort: M05BrowseSort, page: Int
    ) async throws -> [MTBrowseEntry] {
        guard page >= 1, page <= Int.max / Self.pageSize else { throw M05Failure.invalid }
        let offset = (page - 1) * Self.pageSize
        return try await M05ReaderIO.run(.metadata) { token in
            let key = M05ReaderKey(lease, components)
            let (cached, epoch) = self.lock.withLock { (self.cache[key], self.epoch) }
            return try M05PathResolver.withDirectory(lease, components, token) { directory in
                let stamp = Stamp(try M05PathResolver.descriptorInfo(directory.fd))
                if let cached, cached.expires > .now, cached.stamp == stamp {
                    do {
                        let page = try self.entries(
                            from: cached, in: directory, share: share, components: components,
                            sort: sort, offset: offset, token: token
                        )
                        if Stamp(try M05PathResolver.descriptorInfo(directory.fd)) == stamp { return page }
                    } catch is StaleSnapshot {
                        // Names can be deleted or swapped by other SMB clients.
                        // Do not return cached paths or short-fill a valid page.
                    }
                }
                let timestamp = ContinuousClock.now
                var rows: [M05Metadata] = []
                var oversized = false
                if sort == .name {
                    var hints: [Hint] = []
                    try Self.walk(directory, token) { name, inode, kind in
                        guard kind == DT_REG || kind == DT_DIR || kind == DT_UNKNOWN else { return true }
                        if hints.count == Self.snapshotRows { oversized = true; return false }
                        hints.append(Hint(name: name, inode: inode, kind: kind)); return true
                    }
                    if !oversized {
                        let snapshot = Snapshot(stamp: stamp, contents: .names(NameIndex(hints)), access: AccessCache(),
                                                expires: timestamp + Self.ttl, epoch: epoch)
                        do {
                            let output = try self.entries(from: snapshot, in: directory, share: share,
                                                          components: components, sort: sort, offset: offset, token: token)
                            guard Stamp(try M05PathResolver.descriptorInfo(directory.fd)) == stamp else { throw M05Failure.conflict }
                            try token.check(); self.remember(snapshot, key); return output
                        } catch is StaleSnapshot {
                            // A filesystem's readdir inode/type hint can be stale or synthetic.
                            // Rebuild from authoritative nofollow metadata rather than trusting it.
                        }
                    }
                }
                if !oversized {
                    try Self.scan(directory, token) { row in
                        guard rows.count < Self.snapshotRows else { oversized = true; return false }
                        rows.append(row)
                        return true
                    }
                }
                let contents: Contents = oversized ? .oversized : .complete(OrderedRows(rows))
                if oversized { rows.removeAll(keepingCapacity: false) }
                let snapshot = Snapshot(
                    stamp: stamp, contents: contents, access: AccessCache(), expires: timestamp + Self.ttl, epoch: epoch
                )
                let output: [MTBrowseEntry]
                do {
                    output = try self.entries(
                        from: snapshot, in: directory, share: share, components: components,
                        sort: sort, offset: offset, token: token
                    )
                } catch is StaleSnapshot { throw M05Failure.conflict }
                guard Stamp(try M05PathResolver.descriptorInfo(directory.fd)) == stamp else {
                    throw M05Failure.conflict
                }
                try token.check()
                self.remember(snapshot, key)
                return output
            }
        }
    }

    private struct StaleSnapshot: Error {}

    private func entries(
        from snapshot: Snapshot, in directory: M05PathResolver.Directory, share: M05ShareConfiguration,
        components: [String], sort: M05BrowseSort, offset: Int, token: M05IOCancellation
    ) throws -> [MTBrowseEntry] {
        let selected: [M05Metadata]
        let alreadyVerified: Bool
        switch snapshot.contents {
        case let .names(index):
            guard sort == .name else { throw StaleSnapshot() } // promote to a metadata snapshot
            selected = try index.page(in: directory, offset: offset, token: token)
            alreadyVerified = true
        case let .complete(rows):
            selected = rows.page(sort, offset: offset)
            alreadyVerified = false
        case .oversized:
            // An unbounded full directory array is not needed for global
            // ranks: each pass keeps the smallest window above the previous
            // window's last key. Later pages cost extra streaming passes, not
            // extra memory. A seek cursor is not part of the wire contract.
            selected = try Self.select(in: directory, sort: sort, offset: offset, token: token)
            alreadyVerified = false
        }
        return try selected.map { cached in
            try token.check()
            if !alreadyVerified { try Self.revalidate(cached, in: directory) }
            // The per-page lstat is a security check (including for cache hits),
            // not a 5k-entry metadata rescan. Keep sort and returned metadata
            // consistent with the same snapshot for the 60 second cache TTL.
            return try M05PathResolver.entry(
                cached, share: share, directory: directory, components: components + [cached.name],
                access: snapshot.access.resolve(directory, cached.name)
            )
        }
    }

    private static func revalidate(_ row: M05Metadata, in directory: M05PathResolver.Directory) throws {
        guard let info = try M05PathResolver.listedItemInfo(directory, row.name), info.st_ino == row.inode,
              ((info.st_mode & S_IFMT) == S_IFDIR) == row.isDir else { throw StaleSnapshot() }
    }

    private func remember(_ snapshot: Snapshot, _ key: M05ReaderKey) {
        lock.withLock {
            guard snapshot.epoch == epoch, snapshot.expires > .now else { return }
            if let old = cache[key], old.expires > snapshot.expires { return }
            cache = cache.filter { $0.value.expires > .now }
            if cache[key] == nil, cache.count >= 4,
               let oldest = cache.min(by: { $0.value.expires < $1.value.expires }) {
                cache.removeValue(forKey: oldest.key)
            }
            cache[key] = snapshot
        }
    }

    private static func scan(
        _ directory: M05PathResolver.Directory, _ token: M05IOCancellation, _ visit: (M05Metadata) throws -> Bool
    ) throws {
        try walk(directory, token) { name, _, _ in
            guard M05PathResolver.validComponent(name),
                  let info = try M05PathResolver.listedItemInfo(directory, name) else { return true }
            return try visit(M05Metadata(name, info))
        }
    }

    private static func walk(
        _ directory: M05PathResolver.Directory, _ token: M05IOCancellation,
        _ visit: (String, ino_t, UInt8) throws -> Bool
    ) throws {
        // Fresh directory stream for each pass. dup() alone would share the
        // directory position with previous passes via the open description.
        let fd = openat(directory.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw M05PathResolver.failure(errno) }
        guard let stream = fdopendir(fd) else {
            let error = M05PathResolver.failure(errno)
            close(fd)
            throw error
        }
        defer { closedir(stream) }
        while true {
            try token.check()
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw M05PathResolver.failure(errno) }
                return
            }
            let nameLength = Int(item.pointee.d_namlen)
            let name: String? = withUnsafeBytes(of: &item.pointee.d_name) {
                String(bytes: $0.prefix(nameLength), encoding: .utf8)
            }
            guard let name, name != ".", name != ".." else { continue }
            guard try visit(name, item.pointee.d_ino, item.pointee.d_type) else { return }
        }
    }

    private static func select(
        in directory: M05PathResolver.Directory, sort: M05BrowseSort, offset: Int, token: M05IOCancellation
    ) throws -> [M05Metadata] {
        var skipped = 0
        var after: M05Metadata?
        while true {
            let needed = offset - skipped + pageSize
            let limit = min(snapshotRows, needed)
            var window = MaxHeap(sort: sort, limit: limit)
            try scan(directory, token) { row in
                if let after, !sort.precedes(after, row) { return true }
                window.insert(row)
                return true
            }
            if limit == needed {
                return Array(window.rows.sorted(by: sort.precedes).dropFirst(offset - skipped))
            }
            guard window.rows.count == limit else { return [] }
            after = window.rows.first
            skipped += limit
        }
    }

    private struct MaxHeap {
        let sort: M05BrowseSort
        let limit: Int
        var rows: [M05Metadata] = []

        mutating func insert(_ row: M05Metadata) {
            if rows.count < limit {
                var child = rows.count
                rows.append(row)
                while child > 0 {
                    let parent = (child - 1) / 2
                    guard sort.precedes(rows[parent], rows[child]) else { break }
                    rows.swapAt(parent, child)
                    child = parent
                }
            } else if sort.precedes(row, rows[0]) {
                rows[0] = row
                var parent = 0
                while 2 * parent + 1 < rows.count {
                    var child = 2 * parent + 1
                    if child + 1 < rows.count, sort.precedes(rows[child], rows[child + 1]) { child += 1 }
                    guard sort.precedes(rows[parent], rows[child]) else { break }
                    rows.swapAt(parent, child)
                    parent = child
                }
            }
        }
    }
}
