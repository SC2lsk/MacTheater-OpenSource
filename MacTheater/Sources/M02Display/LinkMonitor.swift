// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreGraphics
import ContractKit

// The token is an opaque registration number, never a dereferenced address. Late
// callbacks from a cancelled watch simply miss its removed MainActor registry entry.
private func displayCallback(_: CGDirectDisplayID, _: CGDisplayChangeSummaryFlags, _ info: UnsafeMutableRawPointer?) {
    let token = UInt(bitPattern: info), ts = Date(), tick = DispatchTime.now().uptimeNanoseconds
    Task { @MainActor in LinkMonitor.receive(token, ts, tick) }
}

@MainActor public enum LinkMonitor {
    enum Signal { case callback(Date, UInt64), readback }
    private static var nextToken: UInt = 0
    private static var sinks: [UInt: AsyncStream<Signal>.Continuation] = [:]
    fileprivate static func receive(_ token: UInt, _ ts: Date, _ tick: UInt64) {
        sinks[token]?.yield(.callback(ts, tick))
    }

    static func identities(_ rows: [MTJSON]) -> [String: MTJSON] {
        var result: [String: MTJSON] = [:]
        for row in rows where row["isBuiltin"]?.boolValue == false {
            guard let id = row["displayId"]?.intValue else { continue }
            result[row["uuid"]?.stringValue ?? "session:\(id)"] = row
        }
        return result
    }

    static func transitions(_ old: [MTJSON], _ new: [MTJSON]) -> [String] {
        let a = identities(old), b = identities(new)
        var result: [String] = []
        if a.keys.contains(where: { b[$0] == nil }) { result.append("detached") }
        if b.keys.contains(where: { a[$0] == nil }) { result.append("attached") }
        if !a.isEmpty && b.isEmpty { result.append("headlessEntered") }
        if a.isEmpty && !b.isEmpty { result.append("headlessExited") }
        func changed(_ fields: [String]) -> Bool {
            b.contains { key, row in
                guard let old = a[key] else { return false }
                return fields.contains { old[$0] != row[$0] }
            }
        }
        if changed(["modeId", "pixelWidth", "pixelHeight", "refreshHz"]) { result.append("modeChanged") }
        if changed(["mirrored"]) { result.append("mirrorChanged") }
        if changed(["isHDRCapable"]) { result.append("hdrChanged") }
        return result
    }

    /// Emits initial snapshot, followed by one readback per 500ms leading-edge
    /// window. Cancellation unregisters; an unreadable list is never an empty list.
    public static func watch(scenario: String = "unspecified", emit: @escaping @MainActor (MTEvent) async throws -> Void) async throws {
        let (stream, sink) = AsyncStream<Signal>.makeStream()
        nextToken += 1
        let token = nextToken, info = UnsafeMutableRawPointer(bitPattern: token)
        let status = CGDisplayRegisterReconfigurationCallback(displayCallback, info)
        guard status == .success else { throw NSError(domain: "M02Display.monitor.register", code: Int(status.rawValue)) }
        sinks[token] = sink
        defer {
            sinks.removeValue(forKey: token); sink.finish()
            CGDisplayRemoveReconfigurationCallback(displayCallback, info)
        }
        try await observe(stream: stream, sink: sink, scenario: scenario, read: { try DisplayProbe.readRows() }, emit: emit)
    }

    static func observe(stream: AsyncStream<Signal>, sink: AsyncStream<Signal>.Continuation, scenario: String,
                        read: @MainActor () throws -> [MTJSON], emit: @MainActor (MTEvent) async throws -> Void) async throws {
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        var previous = try read()
        try await emit(DisplayProbe.event(rows: previous, kind: "snapshot", scenario: scenario))
        var first: (Date, UInt64)?
        // Keep the attach timestamp even if HDMI negotiates another mode. Only
        // confirm a final mode when the preceding sample agrees with the readback.
        var seen: (key: String, ts: Date, tick: UInt64)?
        var lastProbeRows = previous
        var count = 0
        for await signal in stream {
            try Task.checkCancellation()
            switch signal {
            case let .callback(ts, tick):
                count += 1
                if first == nil {
                    first = (ts, tick)
                    timer = Task {
                        let now = DispatchTime.now().uptimeNanoseconds
                        let deadline = tick + 500_000_000
                        if now < deadline { try? await Task.sleep(nanoseconds: deadline - now) }
                        if !Task.isCancelled { sink.yield(.readback) }
                    }
                }
                let rows = try read(), current = identities(rows)
                if let anchor = seen, current[anchor.key] == nil { seen = nil }
                let before = identities(lastProbeRows)
                if seen == nil, let (key, _) = current.sorted(by: { $0.key < $1.key }).first(where: {
                    before[$0.key] == nil && $0.value["role"]?.stringValue == "targetJMGO"
                }) {
                    seen = (key, Date(), DispatchTime.now().uptimeNanoseconds)
                }
                lastProbeRows = rows
            case .readback:
                guard let start = first else { continue }
                let rows = try read(), tick = DispatchTime.now().uptimeNanoseconds
                var extra: [String: MTJSON] = ["callbackCount": .number(Double(count)), "firstCallbackUTC": .string(MTISO8601.string(from: start.0)),
                    "callbackToReadbackMs": .number(Double(tick - start.1) / 1e6),
                    "transitions": .array(transitions(previous, rows).map(MTJSON.string)),
                    "reenumeratedUTC": .null, "reenumeratedToStableModeMs": .null, "reenumeratedTarget": .null]
                if let anchor = seen, let final = identities(rows)[anchor.key],
                   let prior = identities(lastProbeRows)[anchor.key], final["modeId"]?.intValue != nil,
                   ["modeId", "pixelWidth", "pixelHeight", "refreshHz", "mirrored"].allSatisfy({ final[$0] == prior[$0] }) {
                    extra["reenumeratedUTC"] = .string(MTISO8601.string(from: anchor.ts))
                    extra["reenumeratedToStableModeMs"] = .number(Double(tick - anchor.tick) / 1e6)
                    extra["reenumeratedTarget"] = .string(anchor.key)
                }
                try await emit(DisplayProbe.event(rows: rows, kind: "reconfigured", scenario: scenario, extra: extra))
                previous = rows; lastProbeRows = rows; first = nil; seen = nil; count = 0; timer = nil
            }
        }
        try Task.checkCancellation()
    }
}
