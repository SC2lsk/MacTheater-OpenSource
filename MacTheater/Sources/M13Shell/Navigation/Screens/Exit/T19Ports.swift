// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum T19Target: String, Sendable { case session, stage }
public struct T19Key: Sendable {
    public let name, current, expected: String
    public init(_ name: String, current: String, expected: String) { self.name = name; self.current = current; self.expected = expected }
}
/// A plan represents a frozen authorized target, not a display-only diff. Include unchanged managed keys too.
public struct T19Plan: Sendable {
    public let sessionID, snapshotID: String
    public let target: T19Target
    public let keys: [T19Key]
    public let preservedB, manualC: [String]
    public init(sessionID: String, snapshotID: String, target: T19Target, keys: [T19Key], preservedB: [String], manualC: [String]) {
        self.sessionID = sessionID; self.snapshotID = snapshotID; self.target = target; self.keys = keys; self.preservedB = preservedB; self.manualC = manualC
    }
}
public enum T19ExitReason: Sendable { case keep, despiteFailure }
public struct T19Receipt: Sendable {
    public let sessionID, snapshotID: String
    public let values: [String: String]
    public init(sessionID: String, snapshotID: String, values: [String:String]) { self.sessionID = sessionID; self.snapshotID = snapshotID; self.values = values }
}
public struct T19Event: Sendable {
    public let name = "state.exit"
    public let sessionID, snapshotID, result: String
    public let restoredCount: Int, failedKeys: [String], elapsedMs: Int
}
public struct T19PortsUnavailable: LocalizedError { public init() {} ; public var errorDescription: String? { "无法使用退户服务，或尚未获得操作授权。" } }
/// No default system adapters. The owner must authorize EACH operation and revalidate plan identity before apply.
@MainActor public struct T19ExitPorts {
    public var canRestore: (T19Plan) -> Bool = { _ in false }
    public var pauseIfNeeded: () async throws -> Bool
    public var prepare: (T19Target) async throws -> T19Plan
    public var apply: (T19Plan) async throws -> Void
    public var readBack: (T19Plan) async throws -> T19Receipt
    public var authorizeExit: (T19Plan, T19ExitReason) async throws -> Void
    public var export: (T19Event) async throws -> Void
    public var record: (T19Event) -> Void
    public init(pauseIfNeeded: @escaping () async throws -> Bool, prepare: @escaping (T19Target) async throws -> T19Plan,
                apply: @escaping (T19Plan) async throws -> Void, readBack: @escaping (T19Plan) async throws -> T19Receipt,
                authorizeExit: @escaping (T19Plan,T19ExitReason) async throws -> Void, export: @escaping (T19Event) async throws -> Void,
                record: @escaping (T19Event) -> Void) {
        self.pauseIfNeeded = pauseIfNeeded; self.prepare = prepare; self.apply = apply; self.readBack = readBack
        self.authorizeExit = authorizeExit; self.export = export; self.record = record
    }
    public static var unavailable: Self { Self(pauseIfNeeded: { throw T19PortsUnavailable() }, prepare: { _ in throw T19PortsUnavailable() }, apply: { _ in throw T19PortsUnavailable() }, readBack: { _ in throw T19PortsUnavailable() }, authorizeExit: { _,_ in throw T19PortsUnavailable() }, export: { _ in throw T19PortsUnavailable() }, record: { _ in }) }
}
