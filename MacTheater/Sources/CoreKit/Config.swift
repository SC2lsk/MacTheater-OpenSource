// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: Config.swift · 责任: 配置读取与写入

import ContractKit
import Darwin
import Foundation

/// 已提交的单键变更；nil 表示键不存在，JSON null 则为 `.null`。
public struct ConfigChange: Sendable {
    public let key: String
    public let oldValue: MTJSON?
    public let newValue: MTJSON?
}

/// 配置客户端。跨模块读配置只能通过本协议，禁止直接读文件。
public protocol ConfigClient: Sendable {
    /// 从内存读取并解码；缺失抛 MT-00-001，类型不符抛解码错误。
    func value<T: Decodable & Sendable>(_ key: String, as: T.Type) throws -> T
    /// 从内存读取，缺失或类型不符返回调用方提供的默认值。
    func value<T: Decodable & Sendable>(_ key: String, default def: T) -> T
    /// 原子提交所属模块的键；越权抛 MT-00-001，失败不发送写入通知。
    func set<T: Encodable & Sendable>(_ key: String, _ value: T) async throws
    /// 订阅此前缀的后续变更，包括外部编辑；每个调用者持有独立的流。
    func observe(_ prefix: String) -> AsyncStream<ConfigChange>
}

/// 平台配置文件位置及模块键空间。
public enum MTConfigPath {
    /// `~/Library/Application Support/MacTheater/config.json`，不创建目录。
    public static var fileURL: URL {
        if let path = ProcessInfo.processInfo.environment["MT_CONFIG_FILE"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTheater/config.json")
    }

    /// 将模块标识（如 M04、04）转换为键前缀；非法模块返回空串。
    public static func prefix(forModule module: String) -> String {
        let lower = module.lowercased()
        let digits = lower.hasPrefix("m") ? String(lower.dropFirst()) : lower
        guard let number = Int(digits), (0...14).contains(number),
              digits == String(format: "%02d", number) else { return "" }
        return "m\(digits)."
    }
}

/// 配置存储。磁盘提交、监听及广播共用串行队列；缓存单独加锁，读者不等待文件 I/O。
public final class ConfigStore: ConfigClient, @unchecked Sendable {
    // 缓存独立的 JSON 片段，避免大整数经 MTJSON.number(Double) 往返丢失精度。
    private typealias Snapshot = [String: Data]
    private static let limit = 256 * 1024
    private let file: URL
    private var backup: URL { file.appendingPathExtension("bak") }
    private let ownerPrefix: String
    private let defaults: Snapshot
    private let queue = DispatchQueue(label: "MacTheater.config.io", qos: .utility)
    private let cacheLock = NSLock()
    private var cache: Snapshot = [:]
    private var subscribers: [UUID: (String, AsyncStream<ConfigChange>.Continuation)] = [:]
    private var directoryWatch: DispatchSourceFileSystemObject?
    private var fileWatch: DispatchSourceFileSystemObject?

    /// 从进程启动上下文 MT_MODULE_ID 绑定模块（缺省为平台 M00）；缺失配置时生成空默认表。
    public convenience init(fileURL: URL) throws {
        let owner = ProcessInfo.processInfo.environment["MT_MODULE_ID"] ?? "M00"
        try self.init(fileURL: fileURL, ownerModule: owner)
    }

    /// 宿主仅能为已装配的三个组件绑定固定命名空间；不更改进程身份。
    package enum CinemaOwner: String { case audio = "M03", player = "M07", browser = "M08" }
    package static func cinemaClient(_ owner: CinemaOwner, fileURL: URL = MTConfigPath.fileURL) throws -> ConfigStore {
        try ConfigStore(fileURL: fileURL, ownerModule: owner.rawValue)
    }

    /// 由运行时绑定模块身份和默认表；不能从待写入的键推导调用方身份。
    init(fileURL: URL, ownerModule: String, defaults: [String: MTJSON] = [:]) throws {
        file = fileURL.standardizedFileURL
        ownerPrefix = MTConfigPath.prefix(forModule: ownerModule)
        guard !ownerPrefix.isEmpty else { throw MTError(code: .configKeyMissing, message: "非法配置模块") }
        self.defaults = try defaults.mapValues { try MTJSONCoding.encoder().encode($0) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try queue.sync {
            _ = try withFileLock { try loadOrRecover() }
            // 同时监听目录及文件：rename 更换 inode，原地编辑则未必产生目录事件。
            directoryWatch = try watch(file.deletingLastPathComponent(), mask: .write, directory: true)
            try attachFileWatch()
            _ = try withFileLock { try loadOrRecover() }
        }
    }

    deinit {
        directoryWatch?.cancel()
        fileWatch?.cancel()
        for (_, stream) in subscribers.values { stream.finish() }
    }

    /// 从并发安全缓存解码指定键；不存在抛 MT-00-001。
    public func value<T: Decodable & Sendable>(_ key: String, as: T.Type) throws -> T {
        guard let data = cacheLock.withLock({ cache[key] }) else {
            throw MTError(code: .configKeyMissing, message: "配置键不存在", detail: key)
        }
        return try MTJSONCoding.decoder().decode(T.self, from: data)
    }

    /// 从缓存读取；缺失或不能解码为 T 时返回 def，不写盘。
    public func value<T: Decodable & Sendable>(_ key: String, default def: T) -> T {
        (try? value(key, as: T.self)) ?? def
    }

    /// 串行合并并原子提交一个键。归属错误、文件超限或 I/O 失败时抛错。
    public func set<T: Encodable & Sendable>(_ key: String, _ value: T) async throws {
        guard key.hasPrefix(ownerPrefix), key.count > ownerPrefix.count else {
            throw MTError(code: .configKeyMissing, message: "配置键不属于当前模块", detail: key)
        }
        let encoder = MTJSONCoding.encoder()
        encoder.outputFormatting.insert(.sortedKeys)
        let data = try encoder.encode(value)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    try self.withFileLock {
                        let previous = try self.loadOrRecover()
                        var next = previous
                        next[key] = data
                        let bytes = try Self.serialize(next)
                        // .atomic 在目标目录写临时文件，再通过 rename 替换目标。
                        try Self.serialize(previous).write(to: self.backup, options: .atomic)
                        try bytes.write(to: self.file, options: .atomic)
                        self.publish(next)
                    }
                })
            }
        }
    }

    /// 注册时即生效；只向此前缀的订阅者发送实际变化，取消消费会注销。
    public func observe(_ prefix: String) -> AsyncStream<ConfigChange> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ConfigChange>.makeStream()
        continuation.onTermination = { [weak self] _ in
            self?.queue.async { [weak self] in self?.subscribers.removeValue(forKey: id) }
        }
        queue.sync { subscribers[id] = (prefix, continuation) }
        return stream
    }

    /// 立即重读并广播增删改；与写操作互斥，主文件损坏时尝试恢复。
    public func reload() throws {
        _ = try queue.sync { try withFileLock { try loadOrRecover() } }
    }

    // 配置本身会被 rename，必须锁住路径稳定的旁路文件，不能锁旧 inode。
    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(file.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw Self.posixError() }
        }
        return try body()
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private enum InvalidFile: Error { case invalidJSON, tooLarge }

    // 有界读取，不能先将任意尺寸的外部文件完整读入内存再判限。
    private static func read(_ url: URL) throws -> Snapshot {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw InvalidFile.tooLarge }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw InvalidFile.invalidJSON
        }
        return try object.mapValues {
            try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
        }
    }

    private static func serialize(_ snapshot: Snapshot) throws -> Data {
        let object = try snapshot.mapValues { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= limit else { throw InvalidFile.tooLarge }
        return data
    }

    @discardableResult
    private func loadOrRecover() throws -> Snapshot {
        let result: Snapshot
        do {
            result = try Self.read(file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            result = defaults
            let bytes = try Self.serialize(result)
            try bytes.write(to: backup, options: .atomic)
            try bytes.write(to: file, options: .atomic)
        } catch is InvalidFile {
            do {
                result = try Self.read(backup)
                MTLog.warn("config.recovery.backup", ["reason": "主配置损坏，已读取有效备份"])
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                result = defaults
                MTLog.critical("config.recovery.defaults", ["reason": "主配置损坏且无备份"])
            } catch is InvalidFile {
                result = defaults
                MTLog.critical("config.recovery.defaults", ["reason": "主配置及备份均损坏"])
            }
            try Self.serialize(result).write(to: file, options: .atomic)
        }
        publish(result)
        return result
    }

    private func publish(_ snapshot: Snapshot) {
        let previous = cacheLock.withLock { let old = cache; cache = snapshot; return old }
        guard !subscribers.isEmpty else { return }
        for key in Set(previous.keys).union(snapshot.keys).sorted() where previous[key] != snapshot[key] {
            let decode: (Data) -> MTJSON? = { try? MTJSONCoding.decoder().decode(MTJSON.self, from: $0) }
            let change = ConfigChange(key: key, oldValue: previous[key].flatMap(decode), newValue: snapshot[key].flatMap(decode))
            for (prefix, stream) in subscribers.values where key.hasPrefix(prefix) { stream.yield(change) }
        }
    }

    private func attachFileWatch() throws {
        let replacement = try watch(file, mask: [.write, .extend, .rename, .delete], directory: false)
        fileWatch?.cancel()
        fileWatch = replacement
    }

    private func watch(_ url: URL, mask: DispatchSource.FileSystemEvent, directory: Bool) throws
        -> DispatchSourceFileSystemObject {
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // 外部编辑可能尚未写完。保留上次有效缓存，后续事件再读，不覆盖编辑器工作。
            if directory { try? self.attachFileWatch() }
            if let updated = try? Self.read(self.file) { self.publish(updated) }
        }
        source.resume()
        return source
    }
}
