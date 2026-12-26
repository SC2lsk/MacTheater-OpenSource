// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M06 · 文件: M06Identity.swift · 责任: 媒体 URI 规范化、稳定身份键、目录键与条目 ID

import ContractKit
import Foundation

/// 一条媒体资源规范化后的身份信息。
///
/// `uri`/`identityKey` 不含 userinfo、query、fragment，同一资源的编码变体归一到同一字符串。
/// - Note: 线程安全。纯计算，不访问文件系统。
struct M06Resource: Sendable, Equatable {
    /// 规范化后的展示 URI（例如 `smb://nas/media/x.mkv`、`file:///tmp/x.mkv`）。
    let uri: String
    /// 取条目用的稳定身份键；T11 等于 `uri`，与真实文件路径、ID 均无派生关系。
    let identityKey: String
    /// 该资源所在目录的规范化 URI（用于按目录偏好）。
    let directoryURI: String
    /// 目录偏好键；T11 等于 `directoryURI`。
    let directoryKey: String
    /// 内容提供方：`smb://` → `.nas`，`file://` → `.local`。
    let provider: MTProvider
}

/// 媒体 URI 解析、稳定 ID 生成与字段校验的纯函数集合。
///
/// - Note: 全部为无状态纯函数，可跨任务并发调用；不读写文件、不持有缓存。
enum M06Identity {
    private static let crockford = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)

    /// 解析条目 URI。
    ///
    /// - Parameter raw: 调用方给出的原始 URI（可带编码变体、首尾空白）。
    /// - Returns: 规范化资源；条目路径必须至少包含共享名 + 文件两段（`file://` 至少一段）。
    /// - Throws: URI 缺失、超长、含不支持组件或路径非法时抛 `MT-00-004`。
    /// - Note: 不接受 userinfo / query / fragment，避免身份键携带秘密或重定向语义。
    static func resource(forItemURI raw: String) throws -> M06Resource {
        let parsed = try parse(raw, kind: .item)
        return makeResource(parsed, includeLastComponent: true)
    }

    /// 解析目录 URI。
    ///
    /// - Parameter raw: 目录 URI；允许以 `/` 结尾（会归一化），共享根至少一段（`file://` 可为 `/`）。
    /// - Returns: 规范化资源，`directoryURI` 为目录本身。
    /// - Throws: URI 非法时抛 `MT-00-004`。
    /// - Note: 不做目录存在性检查；不存在由调用方按 404/空偏好处理。
    static func resource(forDirectoryURI raw: String) throws -> M06Resource {
        let parsed = try parse(raw, kind: .directory)
        return makeResource(parsed, includeLastComponent: false)
    }

    /// 清理调用方提供的展示标题。
    ///
    /// - Parameter raw: 原始标题；`nil` 或全空白表示调用方未提供。
    /// - Returns: 去首尾空白后的标题，或 `nil`（未提供/空）。
    /// - Throws: 超过 512 字节或含控制字符时抛 `MT-00-004`。
    /// - Note: 只在创建或内容观测未变时写入，避免覆盖用户命名。
    static func requestedTitle(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count <= M06Limits.maxTitleBytes else {
            throw MTError(code: .badRequest, message: "标题过长")
        }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw MTError(code: .badRequest, message: "标题含非法字符")
        }
        return trimmed
    }

    /// 未提供标题时用 URI 最后一段作为展示标题。
    ///
    /// - Parameter resource: 已规范化的条目资源。
    /// - Returns: 百分号解码后的文件名；无法得到时返回 `未命名`。
    /// - Throws: 无
    /// - Note: 不解析文件元数据；纯字符串计算。
    static func fallbackTitle(for resource: M06Resource) -> String {
        guard let components = URLComponents(string: resource.uri) else { return "未命名" }
        let last = components.percentEncodedPath.split(separator: "/").last.map(String.init) ?? ""
        let decoded = last.removingPercentEncoding ?? last
        return decoded.isEmpty ? "未命名" : decoded
    }

    /// 把日期转为毫秒整数，用于观察值比较。
    ///
    /// - Parameter date: 解析后的修改时间。
    /// - Returns: `timeIntervalSince1970 * 1000` 四舍五入后的整数。
    /// - Throws: 非有限值或超出可表示范围时抛 `MT-00-004`。
    /// - Note: 用整数比较避免浮点误差导致同一 mtime 被判为变化。
    static func mtimeMilliseconds(_ date: Date) throws -> Int64 {
        let milliseconds = date.timeIntervalSince1970 * 1_000
        guard milliseconds.isFinite, abs(milliseconds) < 9.0e15 else {
            throw MTError(code: .badRequest, message: "修改时间无效")
        }
        return Int64(milliseconds.rounded())
    }

    /// 生成新的媒体条目 ID：`cnt_` + 26 字符 Crockford Base32 ULID。
    ///
    /// - Returns: 入库时分配、搬迁后不随路径变化的稳定 ID。
    /// - Throws: 无
    /// - Note: 时间前缀可排序，后缀使用系统随机源；线程安全。
    static func newItemID() -> String {
        var milliseconds = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
        var characters = [Character](repeating: "0", count: 26)
        for index in (0..<10).reversed() {
            characters[index] = crockford[Int(milliseconds & 31)]
            milliseconds >>= 5
        }
        var generator = SystemRandomNumberGenerator()
        for index in 10..<26 {
            characters[index] = crockford[Int.random(in: 0..<32, using: &generator)]
        }
        return "cnt_" + String(characters)
    }

    // MARK: - 解析与规范化

    private enum Kind { case item, directory }

    private struct Parsed {
        let scheme: String
        let host: String
        let segments: [String]
        let provider: MTProvider
    }

    private static func parse(_ raw: String, kind: Kind) throws -> Parsed {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw invalidURI("媒体 URI 为空") }
        guard trimmed.utf8.count <= M06Limits.maxURIBytes else { throw invalidURI("媒体 URI 过长") }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw invalidURI("媒体 URI 含非法字符")
        }
        guard let components = URLComponents(string: trimmed) else { throw invalidURI("媒体 URI 无效") }
        guard let rawScheme = components.scheme?.lowercased(), rawScheme == "smb" || rawScheme == "file" else {
            throw invalidURI("不支持的媒体 URI 方案")
        }
        guard components.user == nil, components.password == nil,
              components.fragment == nil, components.query == nil else {
            throw invalidURI("媒体 URI 含不允许的组件")
        }
        switch rawScheme {
        case "smb":
            guard let host = components.host, !host.isEmpty, host.utf8.count <= 255,
                  !host.contains(" "), !host.contains("/") else {
                throw invalidURI("共享主机无效")
            }
            // M05 `/v1/stat` 只接受不带端口的 smb URI；这里同样拒绝显式端口，避免身份键无法被读路径解析。
            guard components.port == nil else {
                throw invalidURI("共享 URI 不支持显式端口")
            }
            let segments = try pathSegments(components.percentEncodedPath, allowTrailingSlash: kind == .directory)
            guard segments.count >= (kind == .item ? 2 : 1) else {
                throw invalidURI("媒体路径缺少共享名或文件名")
            }
            return Parsed(scheme: "smb", host: host.lowercased(), segments: segments, provider: .nas)
        default:
            guard components.host == nil || components.host == "" || components.host == "localhost" else {
                throw invalidURI("本机文件 URI 不允许远程主机")
            }
            let segments = try pathSegments(components.percentEncodedPath, allowTrailingSlash: kind == .directory)
            if kind == .item {
                guard !segments.isEmpty else { throw invalidURI("媒体路径缺少文件名") }
            }
            return Parsed(scheme: "file", host: "", segments: segments, provider: .local)
        }
    }

    private static func pathSegments(_ percentEncodedPath: String, allowTrailingSlash: Bool) throws -> [String] {
        guard percentEncodedPath.hasPrefix("/") else { throw invalidURI("媒体路径必须是绝对路径") }
        var path = percentEncodedPath
        if path != "/", path.hasSuffix("/") {
            guard allowTrailingSlash else { throw invalidURI("媒体路径不得以斜杠结尾") }
            path.removeLast()
        }
        if path == "/" { return [] }
        let rawSegments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = rawSegments.first, first.isEmpty else { throw invalidURI("媒体路径无效") }
        var segments: [String] = []
        segments.reserveCapacity(rawSegments.count - 1)
        for rawSegment in rawSegments.dropFirst() {
            guard !rawSegment.isEmpty, let decoded = String(rawSegment).removingPercentEncoding else {
                throw invalidURI("媒体路径含空段或非法编码")
            }
            guard !decoded.isEmpty, decoded != ".", decoded != ".." else {
                throw invalidURI("媒体路径含越界段")
            }
            guard !decoded.contains("/"), !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  decoded.utf8.count <= 1_024 else {
                throw invalidURI("媒体路径段无效")
            }
            segments.append(decoded)
        }
        return segments
    }

    private static func makeResource(_ parsed: Parsed, includeLastComponent: Bool) -> M06Resource {
        let parentSegments = includeLastComponent ? Array(parsed.segments.dropLast()) : parsed.segments
        let uri = canonicalURI(parsed, segments: parsed.segments)
        let directoryURI = canonicalURI(parsed, segments: parentSegments)
        return M06Resource(
            uri: uri, identityKey: uri, directoryURI: directoryURI, directoryKey: directoryURI,
            provider: parsed.provider)
    }

    private static func canonicalURI(_ parsed: Parsed, segments: [String]) -> String {
        let encoded = segments.map(encodeSegment).joined(separator: "/")
        switch parsed.scheme {
        case "smb":
            return "smb://" + parsed.host + "/" + encoded
        default:
            return "file:///" + encoded
        }
    }

    private static func encodeSegment(_ value: String) -> String {
        var output = ""
        output.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            if unreserved.contains(byte) {
                output.append(Character(UnicodeScalar(byte)))
            } else {
                output += String(format: "%%%02X", byte)
            }
        }
        return output
    }

    private static func invalidURI(_ message: String) -> MTError {
        MTError(code: .badRequest, message: message)
    }
}
