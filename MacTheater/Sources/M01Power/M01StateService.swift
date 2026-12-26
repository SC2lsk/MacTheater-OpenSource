// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import OSLog

/// M01's wire codec follows the scalar/object JSON layout of M14 state v1.
/// Keep this adapter local until the shared contract is promoted into ContractKit.
public enum M01StateValue: Codable, Sendable, Equatable {
    case bool(Bool), int(Int64), string(String), object([String: Self])

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let flag = try? value.decode(Bool.self) { self = .bool(flag) }
        else if let count = try? value.decode(Int64.self) { self = .int(count) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else { self = .object(try value.decode([String: Self].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .bool(let flag): try value.encode(flag)
        case .int(let count): try value.encode(count)
        case .string(let text): try value.encode(text)
        case .object(let fields): try value.encode(fields)
        }
    }
}

public struct M01StateChange: Codable, Sendable, Equatable {
    public let key: String
    public let value: M01StateValue
    /// Unscoped writes are rejected; a snapshot's flat value is not an AC+battery backup.
    public let scope: M01PowerScope?

    public init(key: String, value: M01StateValue, scope: M01PowerScope? = nil) {
        self.key = key
        self.value = value
        self.scope = scope
    }
}

public struct M01StateApplyResult: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case applied, unchanged }
    public let key: String
    public let scope: M01PowerScope
    public let status: Status
}

public struct M01StateError: Error, Codable, Sendable, Equatable, LocalizedError {
    public let code: String
    public let message: String
    public var errorDescription: String? { "\(code): \(message)" }

    public init(code: String, message: String) { self.code = code; self.message = message }
    static let unknownKey = Self(code: "MT-14-003", message: "Unregistered root key")
    static let invalidValue = Self(code: "MT-00-004", message: "Invalid key type, scope, or value")
    static let denied = Self(code: "MT-14-003", message: "No matching PM-approved transition")
    static let backend = Self(code: "MT-00-002", message: "System adapter failed or timed out")
    static let originalUnknown = Self(code: "MT-14-003", message: "Cannot verify the current or original value; no write attempted")
    static let rollbackFailed = Self(code: "MT-14-004", message: "Could not verify rollback; stop and inspect the approved scope")
}

public struct M01PowerWriteApproval: Codable, Sendable, Equatable {
    public let key: String
    public let scope: M01PowerScope
    public let original: M01StateValue
    public let target: M01StateValue

    public init(key: String, scope: M01PowerScope, original: M01StateValue, target: M01StateValue) {
        self.key = key; self.scope = scope; self.original = original; self.target = target
    }
}

enum M01RootKey: String, CaseIterable, Sendable {
    case disableSleep = "power.disablesleep"
    case sleep = "power.sleep"
    case displaySleep = "power.displaysleep"
    case diskSleep = "power.disksleep"
    case autoRestart = "power.autorestart"
    case powerNap = "power.powernap"
    case lidWake = "power.lidwake"
    case autoLoginUser = "login.autoLoginUser"
    case spotlight = "spotlight.indexing"
    case softwareUpdate = "swupdate"

    var pmsetArgument: String? {
        switch self {
        case .disableSleep: "disablesleep"
        case .sleep: "sleep"
        case .displaySleep: "displaysleep"
        case .diskSleep: "disksleep"
        case .autoRestart: "autorestart"
        case .powerNap: "powernap"
        case .lidWake: "lidwake"
        default: nil
        }
    }

    var isDuration: Bool { self == .sleep || self == .displaySleep || self == .diskSleep }

    func powerValue(_ raw: Int?) -> M01StateValue? {
        guard let raw else { return nil }
        return isDuration ? .int(Int64(raw)) : PMSetController.bool(raw).map(M01StateValue.bool)
    }

    func valid(_ value: M01StateValue) -> Bool {
        switch (self, value) {
        case (.autoLoginUser, .string(let user)):
            !user.isEmpty && user.utf8.count <= 255 && !user.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        case (.softwareUpdate, .object(let fields)):
            !fields.isEmpty && fields.keys.allSatisfy(["autoCheck", "autoDownload", "criticalInstall", "autoInstallMacOS"].contains)
                && fields.values.allSatisfy { if case .bool = $0 { true } else { false } }
        case (.sleep, .int(let count)), (.displaySleep, .int(let count)), (.diskSleep, .int(let count)):
            (0...1440).contains(count)
        case (.disableSleep, .bool), (.autoRestart, .bool), (.powerNap, .bool), (.lidWake, .bool), (.spotlight, .bool): true
        default: false
        }
    }
}

/// Serializes approval checks and writes. XPC must authenticate before calling this service.
public actor M01StateService {
    public static let allowedKeys = Set(M01RootKey.allCases.map(\.rawValue))
    private let controller: PMSetController
    private let critical: @Sendable (String) -> Void

    private let policy: (@Sendable () throws -> M01MachinePolicy)?

    public init(controller: PMSetController = PMSetController(), policy: (@Sendable () throws -> M01MachinePolicy)? = nil) {
        self.policy = policy
        self.controller = controller
        self.critical = { reason in
            Logger(subsystem: "com.mactheater.daemon", category: "state").critical("\(reason, privacy: .public)")
        }
    }

    /// A nil reading is not a permission to invent a backup. Fetch each time: revocation and expiry are live.
    private var tickets: [UUID: (M01ScopedReading, ContinuousClock.Instant)] = [:]
    public func approvedReadings() throws -> [M01ScopedReading] {
        let active = try policy?()
        let now = ContinuousClock.now
        tickets = tickets.filter { $0.value.1 > now }
        let readings = try (active?.approvals ?? controller.approvals).map { grant in
            M01ScopedReading(nonce: UUID(), baselineSHA256: active?.baselineSHA256, grant: grant, actual: try controller.readPower(resolve(grant.key), scope: grant.scope))
        }
        guard tickets.count + readings.count <= 1024 else { throw M01StateError.denied }
        for reading in readings { tickets[reading.nonce] = (reading, now + .seconds(15)) }
        return readings
    }

    init(controller: PMSetController, critical: @escaping @Sendable (String) -> Void) {
        self.policy = nil; self.controller = controller; self.critical = critical
    }

    public func samplePowerState() throws -> PowerSample {
        let sample = try controller.telemetry()
        return PowerSample(onAC: sample.onAC, batteryPct: sample.batteryPct,
                           lidClosed: ClamshellMonitor.system.lidClosed(), sleepDisabled: sample.sleepDisabled,
                           thermalPressure: PowerSample.systemThermalPressure)
    }

    public func readState(_ keys: [String]) throws -> [String: M01StateValue] {
        guard keys.count <= Self.allowedKeys.count, Set(keys).count == keys.count else { throw M01StateError.invalidValue }
        let resolved = try keys.map(resolve)
        let active = resolved.contains { $0.pmsetArgument != nil } ? try controller.active() : [:]
        var result: [String: M01StateValue] = [:]
        for key in resolved {
            if let argument = key.pmsetArgument {
                result[key.rawValue] = key.powerValue(active[argument])
            } else {
                result[key.rawValue] = try controller.readNonPower(key)
            }
        }
        return result // absent values remain unknown rather than synthesized
    }

    /// Only called by the authenticated wire. Old (unjournaled) apply messages are not accepted.
    public func applyReviewed(_ request: M01ReviewedPowerChange) throws -> [M01StateApplyResult] {
        guard let (ticket, expiry) = tickets.removeValue(forKey: request.nonce), expiry > .now,
              ticket.grant == request.grant, ticket.actual == request.from, ticket.baselineSHA256 == request.baselineSHA256,
              let policy, let current = try? policy(), current.baselineSHA256 == request.baselineSHA256,
              current.approvals.contains(request.grant), request.from != request.to,
              [request.grant.original, request.grant.target].contains(request.from),
              [request.grant.original, request.grant.target].contains(request.to)
        else { throw M01StateError.denied }
        return try apply([.init(key: request.grant.key, value: request.to, scope: request.grant.scope)], grants: current.approvals, expected: request.from)
    }

    public func applyStateChanges(_ changes: [M01StateChange]) throws -> [M01StateApplyResult] {
        // Legacy calls are for injected fixture controllers only and cannot consume an installed release policy.
        guard policy == nil else { throw M01StateError.denied }
        return try apply(changes, grants: controller.approvals, expected: nil)
    }

    private func apply(_ changes: [M01StateChange], grants: [M01PowerWriteApproval], expected: M01StateValue?) throws -> [M01StateApplyResult] {
        guard changes.count <= Self.allowedKeys.count * 2 else { throw M01StateError.invalidValue }
        let resolved = try changes.map { (change: $0, key: try resolve($0.key)) }
        // Validate every input before accessing the backend. T06 owns multi-key transactions/journaling.
        for (change, key) in resolved where !key.valid(change.value) { throw M01StateError.invalidValue }
        guard resolved.count <= 1 else { throw M01StateError.denied }
        guard let (change, key) = resolved.first else { return [] }
        guard key.pmsetArgument != nil else { throw M01StateError.denied } // recognized, read-only in T05
        guard let scope = change.scope, (key == .disableSleep) == (scope == .system) else {
            throw M01StateError.invalidValue
        }
        let matched = grants.filter { $0.key == key.rawValue && $0.scope == scope }
        guard matched.count == 1, let approval = matched.first, key.valid(approval.original), key.valid(approval.target),
              change.value == approval.target || change.value == approval.original else { throw M01StateError.denied }
        guard let previous = try controller.readPower(key, scope: scope),
              previous == approval.original || previous == approval.target else { throw M01StateError.originalUnknown }
        guard expected == nil || previous == expected else { throw M01StateError.originalUnknown }
        if previous == change.value { return [.init(key: change.key, scope: scope, status: .unchanged)] }

        do {
            try controller.writePower(key, scope: scope, value: change.value)
            guard try controller.readPower(key, scope: scope) == change.value else { throw M01StateError.backend }
        } catch {
            // A timed out/failed command may nevertheless have changed state. Verify before reporting rollback.
            let observed = try? controller.readPower(key, scope: scope)
            if observed != previous {
                do {
                    // Don't overwrite a third value (another writer or ambiguous readback).
                    guard observed == change.value else { throw M01StateError.rollbackFailed }
                    try controller.writePower(key, scope: scope, value: previous)
                    guard try controller.readPower(key, scope: scope) == previous else { throw M01StateError.rollbackFailed }
                } catch {
                    critical("MT-14-004: scoped rollback could not be verified")
                    throw M01StateError.rollbackFailed
                }
            }
            throw M01StateError.backend
        }
        return [.init(key: change.key, scope: scope, status: .applied)]
    }

    private func resolve(_ name: String) throws -> M01RootKey {
        guard let key = M01RootKey(rawValue: name) else {
            critical("MT-14-003: rejected unregistered root key") // never log an untrusted key or value
            throw M01StateError.unknownKey
        }
        return key
    }
}
