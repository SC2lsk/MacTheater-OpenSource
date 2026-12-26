// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

public enum PromptIssue: Error, LocalizedError, Equatable, Sendable {
    case invalid, unknownVariable, tooLarge, changed, storage
    case systemPromptEmpty, systemPromptTooLarge, systemPromptControl, systemPromptStorage
    public var errorDescription: String? {
        switch self {
        case .invalid: "请输入有效名称和正文，或选择有效的历史版本。"
        case .unknownVariable: "模板包含未知变量或不完整的双花括号。"
        case .tooLarge: "超出模板容量：最多 32 份，每份 100 版、每版 4 KiB，启用内容合计渲染不超过 8 KiB。"
        case .changed: "其他窗口已修改模板。请先保留草稿，再重新载入。"
        case .storage: "提示词文件不可用、损坏或版本不支持。没有覆盖原文件。"
        case .systemPromptEmpty: "系统提示词不能为空或只有空白。"
        case .systemPromptTooLarge: "系统提示词超出容量：最多 16 KiB。"
        case .systemPromptControl: "系统提示词包含不允许的控制字符（换行、回车、Tab 除外）。"
        case .systemPromptStorage: "系统提示词文件不可用或已损坏。没有覆盖原文件。"
        }
    }
}

public struct PromptContext: Sendable {
    fileprivate let route, device, tools, time: String
    public init(route: String, tools: Set<CinemaTool>, isPhone: Bool, time: Date = Date()) {
        self.route = ["home", "files", "player", "downloads", "browser", "overlay", "offline", "game"].contains(route) ? route : "unknown"
        self.device = isPhone ? "手机" : "本机"
        self.tools = tools.isEmpty ? "无" : tools.map(\.rawValue).sorted().joined(separator: ", ")
        self.time = time.ISO8601Format()
    }
}

/// Template rendering cannot read arbitrary context or alter registered tools.
public enum PromptTemplate {
    /// Legacy name kept for callers that still read `PromptTemplate.safety`.
    /// 1.5.0: the default system prompt is editable; see `SystemPromptStore` and `defaultSystem`.
    public static let safety = defaultSystem

    public static func render(_ template: String, _ context: PromptContext) throws -> String {
        guard template.utf8.count <= 4096 else { throw PromptIssue.tooLarge }
        let controls = CharacterSet.controlCharacters.subtracting(.init(charactersIn: "\n\r\t"))
        guard !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              template.rangeOfCharacter(from: controls) == nil else { throw PromptIssue.invalid }
        var remainder = template[...], result = ""
        while let start = remainder.range(of: "{{") {
            let prefix = remainder[..<start.lowerBound]
            guard !prefix.contains("}}"), let end = remainder[start.upperBound...].range(of: "}}") else { throw PromptIssue.unknownVariable }
            result += prefix
            switch remainder[start.upperBound..<end.lowerBound] {
            case "route": result += context.route
            case "device": result += context.device
            case "tools": result += context.tools
            case "time": result += context.time
            default: throw PromptIssue.unknownVariable
            }
            remainder = remainder[end.upperBound...]
        }
        guard !remainder.contains("}}") else { throw PromptIssue.unknownVariable }
        result += remainder
        guard result.utf8.count <= 8192 else { throw PromptIssue.tooLarge }
        return result
    }
}

public struct PromptCatalog: Sendable {
    public struct Revision: Codable, Equatable, Sendable {
        public let number: Int
        public let date: Date
        public let name: String
        public let text: String
        public let enabled: Bool
    }
    public struct Entry: Identifiable, Codable, Sendable {
        public let id: UUID
        public fileprivate(set) var versions: [Revision]
        fileprivate init(id: UUID, versions: [Revision]) {
            self.id = id; self.versions = versions
        }
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            versions = try container.decode([Revision].self, forKey: .versions)
            guard (1...100).contains(versions.count) else { throw PromptIssue.storage }
        }
        // Only exposed after decoding and validating a non-empty history.
        public var latest: Revision { versions[versions.count - 1] }
    }
    private struct Document: Codable { let schema: Int; let entries: [Entry] }
    public private(set) var entries: [Entry]
    private let directory: URL
    private var snapshot: Data?
    private static let limit = 4 * 1024 * 1024
    private static let largest = PromptContext(route: "downloads", tools: Set(CinemaTool.allCases), isPhone: false)

    public init(directory: URL) throws {
        self.directory = directory
        snapshot = try Self.read(directory)
        guard let snapshot else { entries = []; return }
        guard let doc = try? JSONDecoder().decode(Document.self, from: snapshot), doc.schema == 1,
              doc.entries.count <= 32, Set(doc.entries.map(\.id)).count == doc.entries.count else { throw PromptIssue.storage }
        for entry in doc.entries {
            guard (1...100).contains(entry.versions.count) else { throw PromptIssue.storage }
            for (index, revision) in entry.versions.enumerated() {
                guard revision.number == index + 1 else { throw PromptIssue.storage }
                try Self.validate(revision)
            }
        }
        entries = doc.entries
    }

    private static func read(_ directory: URL) throws -> Data? {
        let file = directory.appendingPathComponent("templates.json")
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw PromptIssue.storage }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid(),
              status.st_nlink == 1, status.st_size > 0, status.st_size <= Self.limit else { throw PromptIssue.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: Self.limit + 1), data.count == status.st_size else { throw PromptIssue.storage }
        return data
    }
    private static func validate(_ revision: Revision) throws {
        guard !revision.name.isEmpty, revision.name.count <= 60, revision.name.utf8.count <= 256,
              revision.name.rangeOfCharacter(from: .controlCharacters) == nil else { throw PromptIssue.invalid }
        _ = try PromptTemplate.render(revision.text, largest)
    }

    public func rendered(_ context: PromptContext) throws -> String {
        guard try Self.read(directory) == snapshot else { throw PromptIssue.changed }
        return try Self.combine(entries, context)
    }
    private static func combine(_ entries: [Entry], _ context: PromptContext) throws -> String {
        let result = try entries.compactMap { entry in
            entry.latest.enabled ? try PromptTemplate.render(entry.latest.text, context) : nil
        }.joined(separator: "\n\n")
        guard result.utf8.count <= 8192 else { throw PromptIssue.tooLarge }
        return result
    }

    @discardableResult public mutating func save(id: UUID?, name: String, text: String, enabled: Bool) throws -> UUID {
        var next = entries
        let target: Int
        if let id {
            guard let index = next.firstIndex(where: { $0.id == id }) else { throw PromptIssue.invalid }
            target = index
        } else {
            guard next.count < 32 else { throw PromptIssue.tooLarge }
            target = next.count
            next.append(Entry(id: UUID(), versions: []))
        }
        let number = next[target].versions.count + 1
        guard number <= 100 else { throw PromptIssue.tooLarge }
        let revision = Revision(number: number, date: Date(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), text: text, enabled: enabled)
        try Self.validate(revision)
        next[target].versions.append(revision)
        _ = try Self.combine(next, Self.largest)
        let data = try JSONEncoder().encode(Document(schema: 1, entries: next))
        guard data.count <= Self.limit else { throw PromptIssue.tooLarge }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(directory.appendingPathComponent("templates.lock").path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
            guard fd >= 0 else { throw PromptIssue.storage }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0, try Self.read(directory) == snapshot else { throw PromptIssue.changed }
            try data.write(to: directory.appendingPathComponent("templates.json"), options: .atomic)
        } catch let issue as PromptIssue { throw issue }
        catch { throw PromptIssue.storage }
        snapshot = data; entries = next
        return next[target].id
    }

    @discardableResult public mutating func duplicate(_ id: UUID) throws -> UUID {
        guard let prior = entries.first(where: { $0.id == id })?.latest else { throw PromptIssue.invalid }
        return try save(id: nil, name: String(prior.name.prefix(55)) + " 副本", text: prior.text, enabled: false)
    }
    public mutating func restore(_ id: UUID, version: Int) throws {
        guard let prior = entries.first(where: { $0.id == id })?.versions.first(where: { $0.number == version }) else { throw PromptIssue.invalid }
        try save(id: id, name: prior.name, text: prior.text, enabled: prior.enabled)
    }
}
