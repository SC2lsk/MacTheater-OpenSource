// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M04 · 文件: MountedVolumes.swift · 责任: 枚举当前挂载的本地外置卷（FileManager 实现 + 可注入枚举器）
import Foundation

/// 一个当前挂载的本地外置卷。路径是规范化后的挂载点（绝对路径、无尾斜杠），显示名一般就是卷名。
public struct M04MountedVolume: Sendable, Equatable, Identifiable {
    /// 规范化挂载点，例如 `/Volumes/Movies`。
    public let path: String
    /// 本地文件页根列表显示的卷名；卷自身没有名字时退回最后一段路径。
    public let displayName: String
    /// 设备本身是否只读挂载。自动授权一律只读，这个标志只用于界面提示。
    public let isReadOnly: Bool

    public var id: String { path }

    public init(path: String, displayName: String? = nil, isReadOnly: Bool = false) {
        let normalized = M04MountedVolumeRules.normalizedPath(path) ?? path
        self.path = normalized
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let leaf = (normalized as NSString).lastPathComponent
        self.displayName = trimmed.isEmpty ? (leaf.isEmpty ? normalized : leaf) : trimmed
        self.isReadOnly = isReadOnly
    }
}

public enum M04MountedVolumeError: Error, LocalizedError, Sendable {
    /// `FileManager.mountedVolumeURLs` 拒绝返回卷列表（例如系统调用失败）。
    case enumerationFailed

    public var errorDescription: String? {
        switch self {
        case .enumerationFailed: "无法读取当前挂载的磁盘卷。"
        }
    }
}

/// 可注入的外置卷枚举器。生产装配使用真实 `FileManager` 实现；测试注入固定列表，
/// 从而完全不依赖真实外置盘。
public protocol M04MountedVolumeDetecting: Sendable {
    func mountedVolumes() throws -> [M04MountedVolume]
}

public enum M04MountedVolumeRules {
    /// 外置卷统一挂载在 `/Volumes` 下；网络卷、系统卷、隐藏卷和磁盘映像辅助卷也被过滤。
    public static let volumeRoot = "/Volumes"
    /// 与本地授权条数上限保持同一量级，避免异常环境（大量自动挂载点）拖垮页面。
    public static let maxVolumes = 64

    /// 规范化绝对路径：折叠 `.`/`..`、去掉尾斜杠、拒绝相对路径/超长路径/含 NUL 路径。
    /// 只做词法规范化，不解析符号链接（挂载点本身就是稳定身份）。
    public static func normalizedPath(_ path: String) -> String? {
        guard !path.isEmpty, path.utf8.count <= 4096, path.hasPrefix("/"),
              !path.utf8.contains(0) else { return nil }
        var value = URL(fileURLWithPath: path).standardizedFileURL.path
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        guard value.hasPrefix("/"), !value.utf8.contains(0) else { return nil }
        return value
    }

    /// 判定一个挂载点是否属于「本地外置卷」。这是纯规则函数，真实枚举与测试注入共用同一套语义：
    /// 必须位于 `/Volumes` 下（卷根 `/` 自然被排除）、本地卷、可浏览、非隐藏（含点开头目录）、
    /// 不是根文件系统。
    public static func isEligible(path: String, isLocal: Bool, isBrowsable: Bool,
                                  isHidden: Bool, isRootFileSystem: Bool) -> Bool {
        guard let normalized = normalizedPath(path) else { return false }
        guard normalized.hasPrefix(volumeRoot + "/") else { return false }
        guard !normalized.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return false }
        return isLocal && isBrowsable && !isHidden && !isRootFileSystem
    }

    /// 规范化并去重枚举结果，按路径排序。只保证形状（绝对路径、显示名回退、上限、排序），
    /// 是否属于 `/Volumes` 由真实枚举的 `isEligible` 保证；注入固定列表因此可以指向测试临时目录。
    public static func normalized(_ volumes: [M04MountedVolume]) -> [M04MountedVolume] {
        var seen = Set<String>()
        var result: [M04MountedVolume] = []
        for volume in volumes {
            if result.count >= maxVolumes { break }
            guard let path = normalizedPath(volume.path) else { continue }
            let key = M04LocalFileAccess.aliasNormalized(path)
            guard seen.insert(key).inserted else { continue }
            let leaf = (path as NSString).lastPathComponent
            let name = volume.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(M04MountedVolume(path: path, displayName: name.isEmpty ? leaf : name,
                                           isReadOnly: volume.isReadOnly))
        }
        return result.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

public struct M04MountedVolumeDetector: M04MountedVolumeDetecting, Sendable {
    private let source: @Sendable () throws -> [M04MountedVolume]

    /// 生产实现：`FileManager.mountedVolumeURLs` + `URLResourceValues`。
    public init() { self.source = { try Self.enumerateSystemVolumes() } }

    /// 测试/预览用固定列表；不访问真实 `/Volumes`。
    public init(volumes: [M04MountedVolume]) {
        self.source = { volumes }
    }

    public init(source: @escaping @Sendable () throws -> [M04MountedVolume]) {
        self.source = source
    }

    public func mountedVolumes() throws -> [M04MountedVolume] {
        M04MountedVolumeRules.normalized(try source())
    }

    private static func enumerateSystemVolumes() throws -> [M04MountedVolume] {
        let keys: [URLResourceKey] = [
            .volumeIsLocalKey, .volumeIsBrowsableKey, .volumeIsRootFileSystemKey,
            .volumeIsReadOnlyKey, .volumeNameKey, .isHiddenKey,
        ]
        // `.skipHiddenVolumes` 过滤 Finder 不显示的辅助卷；其余条件再由 isEligible 统一判定。
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            throw M04MountedVolumeError.enumerationFailed
        }
        var volumes: [M04MountedVolume] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            guard M04MountedVolumeRules.isEligible(
                path: url.path,
                isLocal: values.volumeIsLocal == true,
                isBrowsable: values.volumeIsBrowsable == true,
                isHidden: values.isHidden == true,
                isRootFileSystem: values.volumeIsRootFileSystem == true) else { continue }
            volumes.append(M04MountedVolume(path: url.path, displayName: values.volumeName,
                                            isReadOnly: values.volumeIsReadOnly == true))
        }
        return volumes
    }
}
