// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: MTLocalFiles.swift · 责任: 本地文件授权与浏览的宿主边界（不读取授权文件）
import Foundation

public enum MTLocalFileMode: String, Sendable, CaseIterable, Equatable {
    case readOnly, readWrite
    public var isWritable: Bool { self == .readWrite }
    public var title: String { self == .readWrite ? "读写" : "只读" }
}

public struct MTLocalFileGrant: Identifiable, Sendable, Equatable {
    public let path: String
    public let mode: MTLocalFileMode
    public let grantedAt: Date
    public var id: String { path }
    public var displayName: String {
        guard path != "/" else { return "全部本地文件" }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }
    public init(path: String, mode: MTLocalFileMode, grantedAt: Date) {
        self.path = path; self.mode = mode; self.grantedAt = grantedAt
    }
}

/// 宿主（M04 存储 + 规范化路径判定）注入外壳的同步授权视图。
/// 外壳不能用它替代 macOS TCC；系统仍可能单独询问受保护目录。
@MainActor public protocol MTLocalFileAccessControlling: AnyObject {
    var grants: [MTLocalFileGrant] { get }
    func grantAll(_ mode: MTLocalFileMode) throws
    func grant(path: String, mode: MTLocalFileMode) throws
    func revoke(path: String) throws
    func canRead(_ path: String) -> Bool
    func canWrite(_ path: String) -> Bool
    /// Re-read the host record after another surface changed it.
    func reload()
}

/// 本地文件页的工厂。参数为可选的起始授权根路径（nil = 首页进入的正常入口）；
/// AI 本地优先播放会传入地图条目所属授权根，再按 chain 恢复目录。返回 nil 表示宿主没有
/// 装配本地文件能力，首页保留卡片但明确提示。
public typealias MTLocalFilePageFactory = @MainActor (String?) throws -> MTFilePage?

/// 本地文件页无法打开时给用户的明确原因；首页以提示层显示，不打开空目录。
public enum MTLocalFilePageError: Error, LocalizedError, Sendable {
    case noGrantedRoot
    case rootNotAuthorized
    public var errorDescription: String? {
        switch self {
        case .noGrantedRoot: "还没有可浏览的本地文件。请打开设置 →「本地文件」授权文件夹；插入的外置磁盘会自动以只读方式出现。"
        case .rootNotAuthorized: "该本地目录的授权已失效，请重新授权或重新搜索。"
        }
    }
}
