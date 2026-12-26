// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M06 · 文件: M06Fingerprint.swift · 责任: 有界头尾指纹采样

import ContractKit
import CryptoKit
import Darwin
import Foundation

/// 头尾窗口采样结果。窗口各 16 384 字节；短文件时两段可重叠或相同。
///
/// - Returns: 只读的采样快照。
/// - Throws: 无。
/// - Note: 只含窗口哈希与真实大小，不含文件路径；值类型，可安全跨任务传递。
public struct M06Sample: Sendable, Equatable {
    /// 文件真实字节数（来自 `fstat`）。
    ///
    /// - Returns: 采样时刻内核记录的文件大小。
    /// - Throws: 无。
    /// - Note: 与请求声明的大小无关；文件在采样期间变化时可能已过期。
    public let size: Int64

    /// 头窗口 SHA-256，小写十六进制。
    ///
    /// - Returns: 64 个小写十六进制字符。
    /// - Throws: 无。
    /// - Note: 空文件为 SHA-256 空串结果。
    public let headSha256: String

    /// 尾窗口 SHA-256，小写十六进制。
    ///
    /// - Returns: 64 个小写十六进制字符。
    /// - Throws: 无。
    /// - Note: 空文件为 SHA-256 空串结果。
    public let tailSha256: String

    /// 实际读到的头窗口字节数。
    ///
    /// - Returns: 0…16 384。
    /// - Throws: 无。
    /// - Note: 文件在采样期间被截断时可能小于声明长度。
    public let headBytesRead: Int

    /// 实际读到的尾窗口字节数。
    ///
    /// - Returns: 0…16 384。
    /// - Throws: 无。
    /// - Note: 文件在采样期间被截断时可能小于声明长度。
    public let tailBytesRead: Int

    /// 构造采样结果。
    ///
    /// - Parameters:
    ///   - size: 文件真实字节数。
    ///   - headSha256: 头窗口 SHA-256 小写十六进制。
    ///   - tailSha256: 尾窗口 SHA-256 小写十六进制。
    ///   - headBytesRead: 实际读到的头窗口字节数。
    ///   - tailBytesRead: 实际读到的尾窗口字节数。
    /// - Returns: 不可变的采样快照。
    /// - Throws: 无。
    /// - Note: 值类型，可安全跨任务传递。
    public init(size: Int64, headSha256: String, tailSha256: String, headBytesRead: Int, tailBytesRead: Int) {
        self.size = size
        self.headSha256 = headSha256
        self.tailSha256 = tailSha256
        self.headBytesRead = headBytesRead
        self.tailBytesRead = tailBytesRead
    }

    /// 转为冻结契约的指纹类型。
    ///
    /// - Returns: 只含 `size`、`headSha256`、`tailSha256` 的 `MTFingerprint`。
    /// - Throws: 无。
    /// - Note: 不含读取字节数；纯计算，O(1)。
    public var fingerprint: MTFingerprint {
        MTFingerprint(size: size, headSha256: headSha256, tailSha256: tailSha256)
    }
}

/// 头尾有界采样能力。
///
/// - Returns: 无（协议）。
/// - Throws: 无（协议）。
/// - Note: 实现必须是线程安全的；典型实现为 `M06FileSampler`。
public protocol M06FingerprintSampling: Sendable {
    /// 对只读文件做有界头尾采样；不读整文件。
    ///
    /// - Parameter url: 本机文件 URL。
    /// - Returns: 头尾窗口哈希与真实文件大小。
    /// - Throws: 无法打开/读取、符号链接、目录或其它非普通文件时抛 `MT-06-002`。
    /// - Note: 最多读取 32 768 字节；不缓存、不写文件、不打印路径。
    func sample(_ url: URL) async throws -> M06Sample
    /// NAS sources supply bounded positional reads on an authorized descriptor.
    func sample(size: Int64, read: @Sendable (Int64, Int) async throws -> Data) async throws -> M06Sample
}

public extension M06FingerprintSampling {
    func sample(size: Int64, read: @Sendable (Int64, Int) async throws -> Data) async throws -> M06Sample {
        throw MTError(code: .fingerprintUnrecognized, message: "采样器不支持已授权文件描述符")
    }
}

/// 基于 `pread` 的有界采样器：头尾窗口各最多读取 16 384 字节。
///
/// - Returns: 无状态采样器。
/// - Throws: 无。
/// - Note: 无可变状态，可并发复用；不缓存、不写文件、不打印路径。
public struct M06FileSampler: M06FingerprintSampling {
    /// 头/尾窗口字节上限。
    ///
    /// - Returns: 固定值 16 384。
    /// - Throws: 无。
    /// - Note: 契约基线；测试按该值构造边界样本。
    public static let windowBytes = 16_384

    private typealias PRead = @Sendable (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int

    private let pread: PRead

    /// 创建使用系统 `pread` 的采样器。
    ///
    /// - Returns: 无状态采样器。
    /// - Throws: 无。
    /// - Note: 可并发复用；阻塞 IO 在 utility 全局队列执行，不占用调用方执行器。
    public init() {
        self.init(pread: { Darwin.pread($0, $1, $2, $3) })
    }

    /// 测试注入入口：替换 `pread` 以统计有界读取；不对外公开。
    ///
    /// - Parameter pread: 与 `Darwin.pread` 同签名的读取函数。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: internal，仅 `@testable` 测试可见。
    internal init(pread: @escaping @Sendable (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int) {
        self.pread = pread
    }

    /// 对只读文件做有界头尾采样；不读整文件。
    ///
    /// - Parameter url: 本机文件 URL。非 `file:` 或路径无法打开时按不可读处理。
    /// - Returns: 头尾窗口哈希与真实文件大小。
    /// - Throws: 无法打开/读取、符号链接、目录或其它非普通文件时抛 `MT-06-002`。
    /// - Note: 阻塞 `open`/`fstat`/`pread` 全部在 utility 全局队列执行，只读取最多 32 768 字节；
    ///   不缓存结果，失败信息只含 errno，不回显路径。
    public func sample(_ url: URL) async throws -> M06Sample {
        let path = url.path
        let pread = self.pread
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<M06Sample, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try Self.readSample(path: path, pread: pread) })
            }
        }
    }

    public func sample(size: Int64, read: @Sendable (Int64, Int) async throws -> Data) async throws -> M06Sample {
        guard size >= 0 else { throw Self.failure(EINVAL) }
        let count = Int(min(Int64(Self.windowBytes), size))
        let head = try await read(0, count)
        let tail = try await read(size - Int64(count), count)
        return M06Sample(size: size, headSha256: Self.sha256Hex(head), tailSha256: Self.sha256Hex(tail),
                         headBytesRead: head.count, tailBytesRead: tail.count)
    }

    // MARK: - 内部实现（阻塞 IO，只在 utility 队列执行）

    /// 打开并采样一个普通文件；调用方保证该函数不在协作线程上执行。
    private static func readSample(path: String, pread: PRead) throws -> M06Sample {
        // 本机导入允许 /var 等系统父级别名，但不跟随末段链接；NAS 不走此路径。
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw failure(errno) }
        defer { _ = Darwin.close(fd) }

        return try readSample(fd: fd, pread: pread)
    }

    private static func readSample(fd: Int32, pread: PRead) throws -> M06Sample {
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0 else { throw failure(errno) }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG else { throw failure(kind == S_IFDIR ? EISDIR : EINVAL) }
        guard info.st_size >= 0 else { throw failure(EINVAL) }

        let size = info.st_size
        let window = Int64(windowBytes)
        let headLength = Int(min(size, window))
        let tailOffset: off_t = max(0, size - window)
        let tailLength = Int(min(size, window))
        // 恰好两个窗口；普通文件检查已排除目录/块设备，总读取上限 32 768 字节。
        let head = try readWindow(fd, offset: 0, length: headLength, pread: pread)
        let tail = try readWindow(fd, offset: tailOffset, length: tailLength, pread: pread)
        return M06Sample(
            size: size,
            headSha256: sha256Hex(head),
            tailSha256: sha256Hex(tail),
            headBytesRead: head.count,
            tailBytesRead: tail.count
        )
    }

    /// 读取一个窗口；EINTR 重试，EOF 提前结束并按实际字节返回，不抛错。
    private static func readWindow(_ fd: Int32, offset: off_t, length: Int, pread: PRead) throws -> Data {
        guard length > 0 else { return Data() }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: length, alignment: 16)
        defer { buffer.deallocate() }
        guard let base = buffer.baseAddress else { throw failure(EINVAL) }
        var total = 0
        while total < length {
            let count = pread(fd, base.advanced(by: total), length - total, offset + off_t(total))
            if count < 0 {
                let code = errno
                guard code == EINTR else { throw failure(code) }
                continue
            }
            guard count > 0 else { break }
            total += count
        }
        return Data(bytes: base, count: total)
    }

    /// 计算小写十六进制 SHA-256。
    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 统一构造 `MT-06-002`；detail 只带 errno，不回显路径。
    private static func failure(_ code: Int32) -> MTError {
        MTError(code: .fingerprintUnrecognized, message: "无法读取媒体内容指纹", detail: "errno=\(code)")
    }
}
