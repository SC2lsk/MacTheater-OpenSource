// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ContractKit · 文件: ShareTypes.swift · 责任: SMB 共享与能力探测
//
// 冻结契约。**本文件里不允许出现任何厂商名称。**
// 服务端可能是群晖 / QNAP / TrueNAS / Windows / Samba，能力只能靠探测，不能靠品牌分支。

import Foundation

/// 删除的可恢复策略。按能力探测结果降级，见 FR-FILE-13（v0.6）。
public enum MTRecycleStrategy: String, Codable, Sendable {
    /// 服务端存在回收站目录（如 `#recycle` / `@Recycle`），移入即可
    case server
    /// 服务端无回收站，但共享根可写 → 移入 `<share>/.mt-trash/<timestamp>/`
    case localStash
    /// 都不可写 → 只能二次确认后永久删除
    case confirmPermanent
}

/// 共享能力。由 M05 探测并缓存，供 UI 与其它模块做降级判断。
public struct MTShareCapabilities: Codable, Sendable {
    /// SMB 方言，如 `SMB 3.1.1`；未知时为空串
    public let dialect: String
    /// 服务端是否大小写敏感（Samba 可配，Windows 默认否）
    public let caseSensitive: Bool
    public let recycleStrategy: MTRecycleStrategy
    /// 探测到的服务端回收站路径（相对共享根）；无则 nil
    public let recyclePath: String?
    /// 共享根是否可写
    public let writableRoot: Bool
    /// 服务端文件名归一化形态：`nfc` / `nfd` / `unknown`
    public let nameNormalization: String

    public init(
        dialect: String, caseSensitive: Bool, recycleStrategy: MTRecycleStrategy,
        recyclePath: String? = nil, writableRoot: Bool, nameNormalization: String = "unknown"
    ) {
        self.dialect = dialect
        self.caseSensitive = caseSensitive
        self.recycleStrategy = recycleStrategy
        self.recyclePath = recyclePath
        self.writableRoot = writableRoot
        self.nameNormalization = nameNormalization
    }
}

public struct MTShareInfo: Codable, Sendable {
    public let name: String
    public let host: String
    public let share: String
    public let mountPath: String
    public let connected: Bool
    public let capabilities: MTShareCapabilities

    public init(name: String, host: String, share: String, mountPath: String,
                connected: Bool, capabilities: MTShareCapabilities) {
        self.name = name
        self.host = host
        self.share = share
        self.mountPath = mountPath
        self.connected = connected
        self.capabilities = capabilities
    }
}

/// Ephemeral identity for opening a /stat result, never an authorization by itself.
public struct MTReadIdentity: Codable, Sendable, Equatable {
    public let device: Int32
    public let inode: UInt64
    public let mountGeneration: UUID
    public let authorizationGeneration: UUID?

    public init(device: Int32, inode: UInt64, mountGeneration: UUID, authorizationGeneration: UUID?) {
        self.device = device; self.inode = inode; self.mountGeneration = mountGeneration
        self.authorizationGeneration = authorizationGeneration
    }
}

public struct MTBrowseEntry: Codable, Sendable {
    public let name: String
    /// `smb://host/share/path`
    public let path: String
    /// 本机定位信息，不是访问许可；消费端必须重新查询 /stat、无链接打开并核对描述符身份。
    public let localPath: String
    public let sizeBytes: Int64
    public let mtime: Date
    public let isDir: Bool
    public let readable: Bool
    public let writable: Bool

    public let readIdentity: MTReadIdentity?

    public init(name: String, path: String, localPath: String, sizeBytes: Int64,
                mtime: Date, isDir: Bool, readable: Bool, writable: Bool, readIdentity: MTReadIdentity? = nil) {
        self.readIdentity = readIdentity
        self.name = name
        self.path = path
        self.localPath = localPath
        self.sizeBytes = sizeBytes
        self.mtime = mtime
        self.isDir = isDir
        self.readable = readable
        self.writable = writable
    }
}
