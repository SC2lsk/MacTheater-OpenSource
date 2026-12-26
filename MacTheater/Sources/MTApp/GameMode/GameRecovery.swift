// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

struct RecoveryDecision {
    enum Observation { case alive, ended, unknown }
    enum Decision { case wait, launch, stop }
    private var attempted = false
    mutating func evaluate(game: Observation, parentGone: Bool, eligible: Bool) -> Decision {
        guard !attempted else { return .stop }
        guard parentGone, eligible, game == .ended else { return .wait }
        attempted = true; return .launch
    }
}

/// Only a generation and a one-shot state are persisted. The file is never a
/// source of executable paths, PIDs, bundle IDs or arbitrary launch arguments.
struct GameRecovery: Sendable {
    enum Failure: Error { case unavailable }
    private struct Record: Codable {
        enum Phase: String, Codable { case armed, detached, claimed, consumed }
        let id: UUID
        let phase: Phase
        let time: Date
    }
    let directory: URL
    private func transaction(_ operation: (Record?) -> Record?) throws -> Bool {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("recovery.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else { throw Failure.unavailable }
        // Never let a wedged peer hold the UI actor indefinitely.
        let until = ContinuousClock.now + .milliseconds(100)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < until else { throw Failure.unavailable }
            usleep(1000)
        }
        let file = directory.appendingPathComponent("recovery.json")
        let old: Record?
        do { old = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { old = nil }
        guard let next = operation(old) else { return false }
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        return true
    }
    func arm(_ id: UUID) throws {
        _ = try transaction { _ in Record(id: id, phase: .armed, time: Date()) }
    }
    func detach(_ id: UUID) throws {
        _ = try transaction { row in row?.id == id ? Record(id: id, phase: .detached, time: Date()) : nil }
    }
    func invalidatePrevious() throws {
        _ = try transaction { row in row.map { Record(id: $0.id, phase: .detached, time: Date()) } }
    }
    func claim(_ id: UUID) throws -> Bool {
        try transaction { row in
            guard row?.id == id, row?.phase == .armed else { return nil }
            return Record(id: id, phase: .claimed, time: Date())
        }
    }
    func isArmed(_ id: UUID) throws -> Bool {
        var armed = false
        _ = try transaction { row in armed = row?.id == id && row?.phase == .armed; return nil }
        return armed
    }
    func consume(_ id: UUID) throws -> Bool {
        try transaction { row in
            guard let row, row.id == id, row.phase == .claimed, (0...10).contains(Date().timeIntervalSince(row.time)) else { return nil }
            return Record(id: id, phase: .consumed, time: Date())
        }
    }
}
