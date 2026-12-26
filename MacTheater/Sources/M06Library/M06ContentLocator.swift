// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M06 · 文件: M06ContentLocator.swift · 责任: 媒体 URI 到本机文件定位

import ContractKit
import CoreKit
import Foundation

/// Media fingerprint source. Implementations must explicitly choose how NAS data
/// is opened; do not turn an M05 locator into a URL for deferred consumption.
public protocol M06ContentLocating: Sendable {
    func sample(uri: String, provider: MTProvider, using sampler: any M06FingerprintSampling) async throws -> M06Sample
}

/// 默认定位器：`file:` 直接校验路径，`smb:` 向 M05 查询本机挂载点。
///
/// - Returns: 无状态定位器。
/// - Throws: 无。
/// - Note: 不缓存、不持久化、不写日志；M05 的 localPath 只在单次调用内使用。
public struct M06DefaultContentLocator: M06ContentLocating {
    private let client: MTServiceClient

    /// 创建定位器。
    ///
    /// - Parameter client: 访问 M05 的本机客户端，默认指向 `nas` 端点。
    /// - Returns: 无状态定位器实例。
    /// - Throws: 无。
    /// - Note: 客户端无代理、无缓存；定位结果与 M05 返回的 localPath 都不缓存、不写日志。
    public init(client: MTServiceClient = MTServiceClient(endpoint: .nas, maxRetries: 0)) {
        self.client = client
    }

    /// Only local media can be returned by pathname. NAS consumers must use the
    /// descriptor API and staged sources are not supported here.
    public func localFileURL(for uri: String, provider: MTProvider) async throws -> URL {
        switch provider {
        case .local:
            return try Self.localFileURL(for: uri)
        case .nas, .staged:
            throw Self.unlocatable()
        }
    }

    // MARK: - file: 直接定位

    /// 严格校验 `file:` URI 并返回文件 URL；不访问文件系统。
    private static func localFileURL(for uri: String) throws -> URL {
        guard let components = URLComponents(string: uri), components.scheme?.lowercased() == "file",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil else {
            throw unlocatable()
        }
        let host = components.host?.lowercased() ?? ""
        guard host.isEmpty || host == "localhost" else { throw unlocatable() }
        guard let path = components.percentEncodedPath.removingPercentEncoding,
              isCleanAbsolutePath(path) else {
            throw unlocatable()
        }
        return URL(fileURLWithPath: path)
    }

    // MARK: - smb: 经 M05 定位

    package func openNasFile(for uri: String) async throws -> ReadOnlyMediaFile {
        guard let path = Self.statPath(for: uri), let requested = try? M06Identity.resource(forItemURI: uri),
              requested.provider == .nas else { throw Self.unlocatable() }
        return try await ReadOnlyMediaFile.open {
            let entry = try await client.get(path, as: MTBrowseEntry.self)
            guard let returned = try? M06Identity.resource(forItemURI: entry.path),
                  returned.uri.utf8.elementsEqual(requested.uri.utf8), entry.readable, !entry.isDir,
                  Self.isCleanAbsolutePath(entry.localPath) else { throw Self.unlocatable() }
            return entry
        }
    }

    public func sample(uri: String, provider: MTProvider, using sampler: any M06FingerprintSampling) async throws -> M06Sample {
        guard provider == .nas else { return try await sampler.sample(localFileURL(for: uri, provider: provider)) }
        let file = try await openNasFile(for: uri)
        let sample = try await sampler.sample(size: file.size) { try await file.read(offset: $0, count: $1) }
        try await file.validate()
        return sample
    }

    /// 构造 `/stat?path=<完整 uri>` 请求路径；查询值只允许 RFC 3986 unreserved 字符。
    private static func statPath(for uri: String) -> String? {
        var components = URLComponents()
        components.percentEncodedPath = "/stat"
        components.percentEncodedQuery = "path=" + percentEncodedQueryValue(uri)
        return components.string
    }

    /// 把字符串按 UTF-8 字节编码成只含 unreserved 字符的查询值；其余字节用大写 `%XX`。
    private static func percentEncodedQueryValue(_ value: String) -> String {
        let hexDigits = Array("0123456789ABCDEF".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            guard isUnreserved(byte) else {
                bytes.append(0x25)
                bytes.append(hexDigits[Int(byte >> 4)])
                bytes.append(hexDigits[Int(byte & 0x0F)])
                continue
            }
            bytes.append(byte)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// RFC 3986 unreserved 字符集：`A-Z a-z 0-9 - . _ ~`。
    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
            return true
        default:
            return false
        }
    }

    // MARK: - 校验与错误

    /// 绝对路径、长度有界、不含 NUL，且每个路径段非空、不是 `.` 或 `..`。
    private static func isCleanAbsolutePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count <= 4_096, !path.utf8.contains(0) else { return false }
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        return segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// 统一构造 `MT-06-002`；不含任何路径，避免泄漏本机位置。
    private static func unlocatable() -> MTError {
        MTError(code: .fingerprintUnrecognized, message: "无法定位媒体文件")
    }
}
