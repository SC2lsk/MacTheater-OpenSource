// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: CoreKit · 文件: Log.swift · 责任: 结构化日志 / 轮转 / trace 透传

import Foundation

public enum MTLogLevel: String, Codable, Sendable, Comparable {
    case debug, info, warn, error, critical

    private var rank: Int {
        switch self {
        case .debug: 0
        case .info: 1
        case .warn: 2
        case .error: 3
        case .critical: 4
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

/// 全局日志门面。生产者只提交记录；编码、文件轮转和同步均在后台执行。
public enum MTLog {
    private static let writer = LogWriter()
    private static let threadKey = "org.mactheater.log.trace"
    @TaskLocal internal static var requestTraceId: String?

    public static func configure(module: String, minLevel: MTLogLevel = .info) {
        configure(module: module, minLevel: minLevel, directory: LogWriter.defaultDirectory)
    }

    internal static func configure(module: String, minLevel: MTLogLevel = .info, directory: URL) {
        writer.configure(module: module, level: minLevel, directory: directory)
    }

    public static func debug(_ event: String, _ fields: [String: String] = [:]) {
        writer.submit(.debug, event, fields)
    }

    public static func info(_ event: String, _ fields: [String: String] = [:]) {
        writer.submit(.info, event, fields)
    }

    public static func warn(_ event: String, _ fields: [String: String] = [:]) {
        writer.submit(.warn, event, fields)
    }

    public static func error(_ event: String, _ fields: [String: String] = [:]) {
        writer.submit(.error, event, fields)
    }

    public static func critical(_ event: String, _ fields: [String: String] = [:]) {
        writer.submit(.critical, event, fields)
    }

    /// 兼容同步调用链；可挂起的请求应使用 $requestTraceId.withValue 建立词法作用域。
    public static func setTraceId(_ id: String) {
        Thread.current.threadDictionary[threadKey] = id.isEmpty ? nil : id
    }

    public static var traceId: String {
        if let id = requestTraceId, !id.isEmpty { return id }
        if let id = Thread.current.threadDictionary[threadKey] as? String { return id }
        return newTraceId()
    }

    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

    private static func newTraceId() -> String {
        var millis = UInt64(Date().timeIntervalSince1970 * 1000)
        var bytes = [UInt8](repeating: 0, count: 26)
        for i in (0..<10).reversed() {
            bytes[i] = alphabet[Int(millis & 31)]
            millis >>= 5
        }
        // 后 16 个 Base32 字符恰为 80 个随机位。
        var rng = SystemRandomNumberGenerator()
        for start in [10, 18] {
            var random = rng.next()
            for i in start..<(start + 8) {
                bytes[i] = alphabet[Int(random & 31)]
                random >>= 5
            }
        }
        return "tr_" + String(decoding: bytes, as: UTF8.self)
    }

    /// 等待先前提交的普通和紧急记录写盘。退出或读取文件前调用。
    public static func flush() { writer.flush() }
    public static var droppedCount: Int { writer.droppedCount }
}

private struct LogEntry: Sendable {
    let date: Date
    let level: MTLogLevel
    let event: String
    let trace: String
    let fields: [String: String]

    // 队列按 UTF-8 负载加记录/字段开销计费，避免大量小记录绕过限额。
    var cost: Int {
        fields.reduce(192 + event.utf8.count + trace.utf8.count) {
            $0 + 64 + $1.key.utf8.count + $1.value.utf8.count
        }
    }
}

private final class LogWriter: @unchecked Sendable {
    static var defaultDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["MT_LOG_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacTheater")
    }

    private let normal = DispatchQueue(label: "org.mactheater.log.normal", qos: .utility)
    private let urgent = DispatchQueue(label: "org.mactheater.log.critical", qos: .userInitiated)
    private let gate = NSCondition()
    private let limit = 8 * 1024 * 1024
    // 以下状态均受 gate 保护，文件写入绝不持有 gate。
    private var pending = 0
    private var dropped = 0
    private var level = MTLogLevel.info
    private var sink = LogSink(module: "M00", directory: LogWriter.defaultDirectory)
    var droppedCount: Int { gate.withLock { dropped } }

    func configure(module: String, level: MTLogLevel, directory: URL) {
        // configure 是启动/重配置边界；先结束旧轮次，防止同一路径有两个轮转器。
        gate.lock()
        while pending != 0 { gate.wait() }
        self.level = level
        sink = LogSink(module: module, directory: directory)
        dropped = 0
        gate.unlock()
    }

    func submit(_ level: MTLogLevel, _ event: String, _ fields: [String: String]) {
        let record = LogEntry(date: Date(), level: level, event: event, trace: MTLog.traceId, fields: fields)
        let bytes = record.cost
        gate.lock()
        defer { gate.unlock() }
        guard level >= self.level else { return }
        // 非 debug 不能静默丢失。只有超过总预算才反压；单个超大记录独占预算。
        while bytes > limit - pending {
            if level == .debug { dropped += 1; return }
            if pending == 0 { break }
            gate.wait()
        }
        pending += bytes
        let target = sink
        (level == .critical ? urgent : normal).async {
            let ok = target.write(record)
            self.gate.lock()
            self.pending -= bytes
            if !ok { self.dropped += 1 }
            self.gate.broadcast()
            self.gate.unlock()
        }
    }

    func flush() {
        // 先取快照，再分别对两个队列设栅栏，不要求后来提交的生产者停下来。
        let target = gate.withLock { sink }
        normal.sync {}
        urgent.sync {}
        target.flush()
    }
}

private final class LogSink: @unchecked Sendable {
    let module: String
    private let file: URL
    private let lock = NSLock()
    private let cap: UInt64 = 20 * 1024 * 1024
    private var handle: FileHandle?
    private var length: UInt64 = 0
    private var reportedFailure = false
    private let encoder = JSONEncoder()
    private static let reserved: Set<String> = ["ts", "level", "module", "event", "trace_id"]

    init(module: String, directory: URL) {
        self.module = module
        // module 是显示字段，不允许它改变目标目录。
        let name = module.isEmpty || module.contains("/") || module.utf8.contains(0) ? "unknown" : module
        file = directory.appendingPathComponent(name + ".log")
    }

    func write(_ record: LogEntry) -> Bool {
        lock.withLock {
            do {
                var line = Data([0x7b])
                func field(_ key: String, _ value: String) throws {
                    if line.count > 1 { line.append(0x2c) }
                    line.append(try encoder.encode(key))
                    line.append(0x3a)
                    line.append(try encoder.encode(value))
                }
                let timestamp = record.date.formatted(
                    .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted))
                try field("ts", timestamp)
                try field("level", record.level.rawValue)
                try field("module", module)
                try field("event", record.event)
                try field("trace_id", record.trace)
                for (key, value) in record.fields.sorted(by: { $0.key < $1.key }) where !Self.reserved.contains(key) {
                    try field(key, value)
                }
                line.append(contentsOf: [0x7d, 0x0a])
                var output = try open()
                if length > 0, length + UInt64(line.count) > cap {
                    try rotate()
                    output = try open()
                }
                try output.write(contentsOf: line)
                length += UInt64(line.count)
                if record.level == .critical { try output.synchronize() }
                return true
            } catch {
                try? handle?.close()
                handle = nil
                reportFailure()
                return false
            }
        }
    }

    private func open() throws -> FileHandle {
        if let handle { return handle }
        let manager = FileManager.default
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: file.path) {
            guard manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let output = try FileHandle(forWritingTo: file)
        length = try output.seekToEnd()
        handle = output
        return output
    }

    private func rotate() throws {
        try handle?.close()
        handle = nil
        let manager = FileManager.default
        let oldest = file.appendingPathExtension("4")
        if manager.fileExists(atPath: oldest.path) { try manager.removeItem(at: oldest) }
        for index in (0..<4).reversed() {
            let source = index == 0 ? file : file.appendingPathExtension(String(index))
            if manager.fileExists(atPath: source.path) {
                try manager.moveItem(at: source, to: file.appendingPathExtension(String(index + 1)))
            }
        }
    }

    func flush() {
        lock.withLock {
            do { try handle?.synchronize() } catch { reportFailure() }
        }
    }

    private func reportFailure() {
        guard !reportedFailure else { return }
        reportedFailure = true
        try? FileHandle.standardError.write(contentsOf: Data("MacTheater 日志写盘失败。\n".utf8))
    }
}
