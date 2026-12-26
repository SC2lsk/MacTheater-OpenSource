// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 本机种子选择器：只浏览授权目录及固定种子目录，不调用系统面板。
import Darwin
import Foundation

@MainActor final class CinemaTorrentPicker {
    struct Entry: Identifiable, Equatable {
        let url: URL
        let title: String
        var folder = true
        var managed = false
        var modifiedAt: Date?
        var id: URL { url }
    }

    private struct Location {
        var directory: Entry?
        var rows: [Entry]
        var selection = 0
    }

    private enum ReadFailure: LocalizedError {
        case unavailable, tooLarge
        var errorDescription: String? {
            switch self {
            case .unavailable: "无法读取所选位置。目录或文件可能已移除、未授权，或被替换为链接。"
            case .tooLarge: "种子文件超过 32 MB。"
            }
        }
    }

    private let access: (any MTLocalFileAccessControlling)?
    private let managedDirectory: Entry?
    private var locations: [Location]
    private(set) var initialError: String?
    var rows: [Entry] { locations[locations.count - 1].rows }
    var selection: Int { locations[locations.count - 1].selection }
    var directory: Entry? { locations.last?.directory }
    var selected: Entry? { rows.indices.contains(selection) ? rows[selection] : nil }

    init(access: (any MTLocalFileAccessControlling)?, browserDirectory: URL?) {
        self.access = access
        access?.reload() // Includes current removable volumes, using the same policy as Local Files.
        var roots = (access?.grants ?? []).compactMap { grant -> Entry? in
            guard grant.path.hasPrefix("/"), access?.canRead(grant.path) == true else { return nil }
            return Entry(url: URL(fileURLWithPath: grant.path, isDirectory: true), title: grant.displayName)
        }.sorted { Self.nameOrder($0, $1) }
        let managed = browserDirectory.flatMap { url -> Entry? in
            guard url.isFileURL else { return nil }
            return Entry(url: url, title: "浏览器种子 · Torrents", managed: true)
        }
        managedDirectory = managed
        if let managed {
            roots.removeAll { $0.url.path == managed.url.path }
            roots.insert(managed, at: 0)
        }
        locations = [Location(rows: roots)]
        if let managed {
            do { try enter(managed) }
            catch {
                // First launch may not have downloaded a seed yet. Still land at the
                // requested location and allow B to select another authorized source.
                initialError = error.localizedDescription
                locations.append(Location(directory: managed, rows: []))
            }
        }
    }

    func move(_ delta: Int) { select(min(max(0, selection + delta), max(0, rows.count - 1))) }

    func select(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        locations[locations.count - 1].selection = index
    }

    func back() -> Bool {
        guard locations.count > 1 else { return false }
        locations.removeLast()
        return true
    }

    func enter(_ entry: Entry) throws {
        guard entry.folder else { throw ReadFailure.unavailable }
        // Re-entering Torrents via an authorized parent still uses the managed rules.
        let entry = managedDirectory.flatMap { $0.url.path == entry.url.path ? $0 : nil } ?? entry
        guard entry.managed || access?.canRead(entry.url.path) == true else { throw ReadFailure.unavailable }
        let fd = Self.openDirectory(entry.url)
        guard fd >= 0 else { throw ReadFailure.unavailable }
        guard let directoryStream = fdopendir(fd) else { close(fd); throw ReadFailure.unavailable }
        defer { closedir(directoryStream) }
        var rows: [Entry] = []
        while true {
            errno = 0
            guard let item = readdir(directoryStream) else {
                if errno != 0 { throw ReadFailure.unavailable }
                break
            }
            let length = Int(item.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &item.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }),
                  !name.hasPrefix(".") else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let type = info.st_mode & S_IFMT
            let isDirectory = type == S_IFDIR
            // The managed location is deliberately flat and seed-only. The browser saves
            // directly here; other locations use the usual local-file read grants.
            guard (isDirectory && !entry.managed) ||
                    (type == S_IFREG && (!entry.managed || info.st_nlink == 1) &&
                     (name as NSString).pathExtension.lowercased() == "torrent") else { continue }
            let url = entry.url.appendingPathComponent(name, isDirectory: isDirectory)
            guard entry.managed || access?.canRead(url.path) == true else { continue }
            let modifiedAt = isDirectory ? nil : Date(timeIntervalSince1970:
                Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            rows.append(Entry(url: url, title: name, folder: isDirectory, managed: entry.managed,
                              modifiedAt: modifiedAt))
        }
        rows.sort {
            if $0.folder != $1.folder { return $0.folder }
            if !$0.folder, $0.modifiedAt != $1.modifiedAt {
                return ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast)
            }
            return Self.nameOrder($0, $1)
        }
        locations.append(Location(directory: entry, rows: rows))
    }

    func read(_ entry: Entry) async throws -> Data {
        guard !entry.folder, !entry.managed, entry.url.pathExtension.lowercased() == "torrent",
              let directory, !directory.managed, entry.url.deletingLastPathComponent().path == directory.url.path,
              access?.canRead(entry.url.path) == true else {
            throw ReadFailure.unavailable
        }
        // Read the validated regular file descriptor before handing any content to M10.
        // Reopening by URL in the engine could follow a link substituted after validation.
        return try await Task.detached { try Self.readSeed(at: entry.url) }.value
    }

    private static func nameOrder(_ lhs: Entry, _ rhs: Entry) -> Bool {
        let order = lhs.title.localizedStandardCompare(rhs.title)
        return order == .orderedSame ? lhs.url.path < rhs.url.path : order == .orderedAscending
    }

    private nonisolated static func openDirectory(_ url: URL) -> Int32 {
        // Walk each path component relative to the already opened parent; never follow links.
        var fd = open("/", O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard fd >= 0 else { return -1 }
        for component in url.pathComponents where component != "/" {
            guard component != ".", component != ".." else { close(fd); return -1 }
            let next = openat(fd, component, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            close(fd)
            guard next >= 0 else { return -1 }
            fd = next
        }
        return fd
    }

    private nonisolated static func readSeed(at url: URL) throws -> Data {
        let directory = openDirectory(url.deletingLastPathComponent())
        guard directory >= 0 else { throw ReadFailure.unavailable }
        defer { close(directory) }
        let fd = openat(directory, url.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ReadFailure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ReadFailure.unavailable }
        let limit = 32 * 1024 * 1024
        guard info.st_size <= limit else { throw ReadFailure.tooLarge }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw ReadFailure.tooLarge }
        return data
    }
}
