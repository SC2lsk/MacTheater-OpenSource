// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// User-editable system prompt, stored as `system-prompt.json` next to the prompt templates.
///
/// * A missing file means "use the built-in default" (`PromptTemplate.defaultSystem`).
/// * Saving validates first (non-blank, no control characters except LF/CR/TAB, ≤ 16 KiB)
///   and writes atomically, so a crash can never leave a half-written file.
/// * The template catalog (`templates.json`, 32 entries / 100 versions / 4 KiB each) is a
///   separate file and is untouched by this store.
public struct SystemPromptStore: Sendable {
    public static let limit = 16 * 1024
    public static let fileName = "system-prompt.json"
    /// Encoded file cap: 16 KiB of text plus JSON escaping for newlines/quotes.
    private static let fileLimit = 64 * 1024
    private static let schema = 1

    private struct Document: Codable {
        let schema: Int
        let text: String
    }
    private enum ReadResult { case missing, data(Data) }

    private let directory: URL
    public init(directory: URL) { self.directory = directory }
    private var file: URL { directory.appendingPathComponent(Self.fileName) }

    /// Shared validation for saving, loading and the provider request path.
    /// Rejects blank text, control characters other than LF/CR/TAB, and > 16 KiB (UTF-8).
    public static func validate(_ text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PromptIssue.systemPromptEmpty }
        let controls = CharacterSet.controlCharacters.subtracting(.init(charactersIn: "\n\r\t"))
        guard text.rangeOfCharacter(from: controls) == nil else { throw PromptIssue.systemPromptControl }
        guard text.utf8.count <= limit else { throw PromptIssue.systemPromptTooLarge }
    }

    /// The saved system prompt, or the built-in default when no file exists.
    /// A malformed or unreadable file throws and is left untouched.
    public func load() throws -> String {
        switch try Self.read(file) {
        case .missing:
            return PromptTemplate.defaultSystem
        case .data(let data):
            guard let document = try? JSONDecoder().decode(Document.self, from: data), document.schema == Self.schema else {
                throw PromptIssue.systemPromptStorage
            }
            try Self.validate(document.text)
            return document.text
        }
    }

    /// Validates and atomically writes the system prompt.
    public func save(_ text: String) throws {
        try Self.validate(text)
        let data = try JSONEncoder().encode(Document(schema: Self.schema, text: text))
        guard data.count <= Self.fileLimit else { throw PromptIssue.systemPromptTooLarge }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
        } catch {
            throw PromptIssue.systemPromptStorage
        }
    }

    /// Removes the stored override (if any) and returns the built-in default again.
    @discardableResult public func reset() throws -> String {
        if unlink(file.path) != 0 && errno != ENOENT { throw PromptIssue.systemPromptStorage }
        return PromptTemplate.defaultSystem
    }

    private static func read(_ file: URL) throws -> ReadResult {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return .missing }
            throw PromptIssue.systemPromptStorage
        }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid(),
              status.st_nlink == 1, status.st_size > 0, status.st_size <= Self.fileLimit else {
            throw PromptIssue.systemPromptStorage
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: Self.fileLimit + 1), data.count == status.st_size else {
            throw PromptIssue.systemPromptStorage
        }
        return .data(data)
    }
}
