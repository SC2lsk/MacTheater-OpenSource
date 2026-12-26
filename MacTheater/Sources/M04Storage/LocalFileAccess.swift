// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M04 · 文件: LocalFileAccess.swift · 责任: 本地文件访问授权（只读/读写）的持久记录与规范化路径判定
import Darwin
import Foundation

/// One local-filesystem authorization. The path is canonical (absolute, symlinks resolved) so
/// later access checks cannot be redirected by replacing a component with a link.
public struct M04LocalGrant: Codable, Sendable, Equatable, Identifiable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case readOnly, readWrite
        public var isWritable: Bool { self == .readWrite }
        public var title: String { self == .readWrite ? "读写" : "只读" }
    }

    public let path: String
    public var mode: Mode
    public let grantedAt: Date

    public var id: String { path }
    /// "/" means every local file; the label is used only in the UI.
    public var displayName: String {
        guard path != "/" else { return "全部本地文件" }
        return (path as NSString).lastPathComponent.isEmpty ? path : (path as NSString).lastPathComponent
    }

    public init(path: String, mode: Mode, grantedAt: Date = Date()) {
        self.path = path
        self.mode = mode
        self.grantedAt = grantedAt
    }
}

/// Synchronous authorization store shared by the cinema UI, the local file browser and the
/// download target validator. The record is intentionally not a macOS TCC replacement: macOS may
/// still ask for protected folders (Desktop/Documents/Downloads) or full disk access.
public final class M04LocalFileAccess: @unchecked Sendable {
    public enum AccessError: Error, LocalizedError, Sendable {
        case invalidPath
        case notDirectory
        case tooManyGrants
        case persistenceFailed

        public var errorDescription: String? {
            switch self {
            case .invalidPath: "路径必须是不含空字符的绝对路径。"
            case .notDirectory: "只能授权已存在的文件夹。"
            case .tooManyGrants: "授权条目过多，请先撤销部分目录。"
            case .persistenceFailed: "本地授权记录无法保存，请检查应用支持目录权限。"
            }
        }
    }

    private struct Record: Codable, Sendable {
        var version: Int
        var grants: [M04LocalGrant]

        init(version: Int = 1, grants: [M04LocalGrant]) {
            self.version = version; self.grants = grants
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            grants = try container.decode([M04LocalGrant].self, forKey: .grants)
        }
    }

    private let fileURL: URL
    private let lock = NSLock()
    private var cache: [M04LocalGrant] = []
    private let maxGrants = 64
    /// Set when the persisted record exists but could not be read. The UI must not present an
    /// empty list as a confirmed revocation in that case.
    public private(set) var loadError: String?

    /// Default location: `~/Library/Application Support/MacTheater/LocalFileAccess/grants.json`.
    public convenience init() {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTheater", isDirectory: true)
        self.init(fileURL: base.appendingPathComponent("LocalFileAccess/grants.json"))
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
        load()
    }

    /// 授权记录的落盘位置。伴随记录（如外置卷自动授权登记表 `auto-volumes.json`）放在同一私有目录，
    /// 便于测试用显式 fileURL 完全隔离。
    public var recordFileURL: URL { fileURL }

    /// Current grants ordered by specificity (longest path first), without opening any file.
    public func grants() -> [M04LocalGrant] {
        lock.lock(); defer { lock.unlock() }
        return cache
    }

    public func effectiveMode(for path: String) -> M04LocalGrant.Mode? {
        guard let canonical = Self.canonical(path) else { return nil }
        let checked = Self.aliasNormalized(canonical)
        lock.lock(); defer { lock.unlock() }
        return matchingGrant(checked, in: cache)?.mode
    }

    public func canRead(_ path: String) -> Bool { effectiveMode(for: path) != nil }

    public func canWrite(_ path: String) -> Bool { effectiveMode(for: path)?.isWritable == true }

    /// Grant exactly one folder. A child grant overrides a wider grant for that subtree;
    /// granting "/" behaves like `grantAll` because it is the widest possible scope.
    @discardableResult
    public func grant(path: String, mode: M04LocalGrant.Mode) throws -> [M04LocalGrant] {
        guard let canonical = Self.canonical(path) else { throw AccessError.invalidPath }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory) else {
            throw AccessError.invalidPath
        }
        guard isDirectory.boolValue else { throw AccessError.notDirectory }
        if canonical == "/" { return try grantAll(mode: mode) }
        lock.lock(); defer { lock.unlock() }
        var next = cache.filter { $0.path != canonical }
        if next.count >= maxGrants { throw AccessError.tooManyGrants }
        next.append(.init(path: canonical, mode: mode))
        next = Self.sorted(next)
        try persist(next)
        cache = next
        return next
    }

    /// Replace every previous grant with the local root. Both quick-menu actions use this so
    /// "全只读" and "全读写" always leave one unambiguous widest scope.
    @discardableResult
    public func grantAll(mode: M04LocalGrant.Mode) throws -> [M04LocalGrant] {
        lock.lock(); defer { lock.unlock() }
        let next = [M04LocalGrant(path: "/", mode: mode)]
        try persist(next)
        cache = next
        return next
    }

    @discardableResult
    public func revoke(path: String) throws -> [M04LocalGrant] {
        guard let canonical = Self.canonical(path), let lexical = Self.lexical(path) else { throw AccessError.invalidPath }
        // A component may have been replaced by a symlink after the grant was stored. Match the
        // stored path identity (including the /var vs /private/var alias) as well, otherwise the
        // old grant would be impossible to revoke.
        var identities = Set([path, canonical, lexical].map(Self.aliasNormalized))
        identities.insert(Self.aliasNormalized(path))
        lock.lock(); defer { lock.unlock() }
        let next = cache.filter { !identities.contains(Self.aliasNormalized($0.path)) }
        guard next.count != cache.count else { return cache }
        try persist(next)
        cache = next
        return next
    }

    public func revokeAll() throws -> [M04LocalGrant] {
        lock.lock(); defer { lock.unlock() }
        try persist([])
        cache = []
        return []
    }

    // MARK: - Path rules

    /// Lexical absolute path used only for storage identity. `..` is folded without following
    /// symlinks; access decisions never use this form.
    static func lexical(_ path: String) -> String? {
        guard !path.isEmpty, path.utf8.count <= 4096, path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        var value = URL(fileURLWithPath: path).standardizedFileURL.path
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        guard value.hasPrefix("/"), !value.utf8.contains(0) else { return nil }
        return value
    }

    /// Resolve symlinks component by component, in the same order as the kernel. Nonexistent
    /// trailing components are kept literally. This is deliberately different from
    /// `URL.resolvingSymlinksInPath()`, which returns a wholly nonexistent path unchanged and
    /// therefore would let `grant/link-out/newfile` or `grant/link/../escaped` escape the grant.
    static func canonical(_ path: String) -> String? {
        guard !path.isEmpty, path.utf8.count <= 4096, path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        var pending = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var resolved: [String] = []
        var followed = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component == "." { continue }
            if component == ".." {
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            let candidate = "/" + (resolved + [component]).joined(separator: "/")
            var info = stat()
            if lstat(candidate, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFLNK {
                    followed += 1
                    guard followed <= 40 else { return nil }
                    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
                    let count = buffer.withUnsafeMutableBufferPointer { pointer in
                        readlink(candidate, pointer.baseAddress, pointer.count - 1)
                    }
                    guard count > 0, count < buffer.count else { return nil }
                    let target = String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    guard !target.isEmpty, !target.utf8.contains(0) else { return nil }
                    if target.hasPrefix("/") { resolved = [] }
                    // Feed the target's components back through the same loop so `..` after a
                    // symlink follows kernel semantics, not lexical folding.
                    pending = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init) + pending
                } else {
                    // `realpath` gives the on-disk spelling (case-insensitive volumes) and
                    // collapses any earlier aliases.
                    guard let actual = resolvedExisting(candidate) else { return nil }
                    resolved = actual.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                }
            } else if errno == ENOENT {
                // Missing parent or leaf: keep the literal name. A later `..` still pops it.
                resolved.append(component)
            } else {
                return nil
            }
        }
        let value = "/" + resolved.joined(separator: "/")
        return value == "/" ? "/" : value
    }

    private static func resolvedExisting(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else { return nil }
        var value = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }

    private func matchingGrant(_ canonical: String, in grants: [M04LocalGrant]) -> M04LocalGrant? {
        // `grants` is kept longest-first, so the first match is the most specific.
        for grant in grants where Self.contains(Self.aliasNormalized(grant.path), canonical) { return grant }
        return nil
    }

    /// macOS exposes `/var`, `/tmp` and `/etc` as aliases under `/private`. `realpath` returns
    /// the `/private` spelling; records written by older builds may use the short spelling.
    /// Normalize only these known system aliases, never arbitrary user paths.
    static func aliasNormalized(_ path: String) -> String {
        for name in ["var", "tmp", "etc"] where path == "/private/\(name)" || path.hasPrefix("/private/\(name)/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    static func contains(_ root: String, _ child: String) -> Bool {
        if root == "/" { return child.hasPrefix("/") }
        return child == root || child.hasPrefix(root + "/")
    }

    private static func sorted(_ grants: [M04LocalGrant]) -> [M04LocalGrant] {
        grants.sorted { lhs, rhs in
            if lhs.path.count != rhs.path.count { return lhs.path.count > rhs.path.count }
            return lhs.path < rhs.path
        }
    }

    // MARK: - Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
            guard data.count <= 64 * 1024 else { throw AccessError.persistenceFailed }
            let record = try JSONDecoder().decode(Record.self, from: data)
            guard record.version == 1 else {
                loadError = "本地授权记录版本不受支持（\(record.version)）；未应用任何本地文件授权。"
                return
            }
            if record.grants.count > maxGrants {
                loadError = "本地授权记录超过 \(maxGrants) 条；只载入最具体的 \(maxGrants) 条，请撤销多余目录。"
            }
            var seen = Set<String>()
            let validated = record.grants.prefix(maxGrants).compactMap { grant -> M04LocalGrant? in
                guard let key = Self.lexical(grant.path), seen.insert(key).inserted else { return nil }
                // Preserve the stored spelling: canonicalizing a record at load time would let a
                // later symlink replacement silently move an existing grant.
                var path = grant.path
                while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
                guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
                // A persisted grant may point at a folder that has since been removed. Keep it
                // visible so the user can revoke it; access checks cannot match a missing parent
                // unless the path itself is still contained by a wider grant.
                return .init(path: path, mode: grant.mode, grantedAt: grant.grantedAt)
            }
            if validated.count != min(record.grants.count, maxGrants), loadError == nil {
                loadError = "本地授权记录中有无法识别的条目，已忽略；请重新授权并撤销旧记录。"
            }
            cache = Self.sorted(validated)
        } catch {
            loadError = "本地授权记录无法读取，未把它当作已撤销；请检查 \(fileURL.path)"
        }
    }

    /// Fill in a missing grant set explicitly. A fresh install has no record and therefore no
    /// local file access until the user grants it.
    private func persist(_ grants: [M04LocalGrant]) throws {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Record(grants: grants))
            try Self.atomicWrite(data, to: fileURL)
            loadError = nil
        } catch {
            throw AccessError.persistenceFailed
        }
    }

    /// 原子写私有记录（同目录临时文件 0600 -> replace）。同一 target 内的记录（如自动外置卷登记表）
    /// 复用这一实现，保证失败不暴露半截文件、成功保持 0600。
    static func atomicWrite(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".record-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw AccessError.persistenceFailed
        }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw AccessError.persistenceFailed
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        // `replaceItemAt` preserves the restrictive mode on the visible file; removing the target
        // first would briefly expose a missing authorization record.
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        // `replaceItemAt` may preserve the previous inode's mode; enforce the record's own mode.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
