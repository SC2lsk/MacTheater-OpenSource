// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// Unknown telemetry is not silently converted to false or zero.
public struct PMSetTelemetry: Codable, Sendable, Equatable {
    public let onAC: Bool?
    public let batteryPct: Int?
    public let sleepDisabled: Bool?

    public init(onAC: Bool?, batteryPct: Int?, sleepDisabled: Bool?) {
        self.onAC = onAC; self.batteryPct = batteryPct; self.sleepDisabled = sleepDisabled
    }
}

public enum M01PowerScope: String, Codable, Sendable, CaseIterable {
    case ac, battery, system

    var selector: String? {
        switch self {
        case .ac: "-c"
        case .battery: "-b"
        case .system: nil // The only global operation is explicitly mapped below.
        }
    }
}

public enum PMSetOutput {
    /// Split only at whitespace and only interpret a fixed list of known keys.
    /// The active sleep setting can include a trailing '(sleep prevented by …)' note.
    public static func settings(_ output: String) -> [String: Int] {
        let recognized: Set<String> = ["disablesleep", "sleep", "displaysleep", "disksleep", "autorestart", "powernap", "lidwake"]
        var values: [String: Int] = [:]
        var seen: Set<String> = []
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { continue }
            let field = parts[0].lowercased()
            let key = field == "sleepdisabled" ? "disablesleep" : field
            guard recognized.contains(key) else { continue }
            if !seen.insert(key).inserted {
                values.removeValue(forKey: key)
            } else if let value = Int(parts[1]), value >= 0 {
                values[key] = value
            }
        }
        return values
    }

    public static func profiles(_ output: String) -> [M01PowerScope: [String: Int]] {
        var buffers: [M01PowerScope: [String]] = [:]
        var scope: M01PowerScope?
        var observed: Set<M01PowerScope> = []
        var ambiguous: Set<M01PowerScope> = []
        for line in output.components(separatedBy: .newlines) {
            switch line.trimmingCharacters(in: .whitespaces) {
            case "AC Power:": scope = .ac
            case "Battery Power:": scope = .battery
            default:
                if !line.isEmpty, line.first?.isWhitespace == false { scope = nil }
                if let scope { buffers[scope, default: []].append(line) }
                continue
            }
            if let scope {
                if !observed.insert(scope).inserted { ambiguous.insert(scope) }
                if buffers[scope] == nil { buffers[scope] = [] }
            }
        }
        return buffers.filter { !ambiguous.contains($0.key) }.mapValues { settings($0.joined(separator: "\n")) }
    }

    public static func battery(_ output: String) -> (onAC: Bool?, percent: Int?) {
        let lines = output.split(whereSeparator: \.isNewline)
        let header = lines.first?.trimmingCharacters(in: .whitespaces) ?? ""
        let onAC: Bool? = switch header {
        case "Now drawing from 'AC Power'": true
        case "Now drawing from 'Battery Power'": false
        default: nil
        }
        let batteries = lines.dropFirst().filter { $0.contains("InternalBattery") }
        guard batteries.count == 1, let line = batteries.first else { return (onAC, nil) }
        let fields = line.split(whereSeparator: { $0.isWhitespace || $0 == ";" })
        let percentages = fields.compactMap { field -> Int? in
            guard field.last == "%", let value = Int(field.dropLast()), (0...100).contains(value) else { return nil }
            return value
        }
        return (onAC, percentages.count == 1 ? percentages[0] : nil)
    }
}

public struct PMSetController: Sendable {
    typealias Runner = @Sendable (String, [String]) throws -> String
    private let run: Runner
    private let systemPreference: @Sendable (String) -> [String: M01StateValue]
    let approvals: [M01PowerWriteApproval]

    /// Production entry points must explicitly inject PM-reviewed approvals. The default is read-only.
    public init(approvedWrites: [M01PowerWriteApproval] = []) {
        self.init(approvedWrites: approvedWrites, run: Self.runFixedCommand, preference: Self.readPreference)
    }

    init(approvedWrites: [M01PowerWriteApproval] = [], run: @escaping Runner,
         preference: @escaping @Sendable (String) -> [String: M01StateValue] = { _ in [:] }) {
        self.approvals = approvedWrites
        self.run = run
        self.systemPreference = preference
    }

    public func telemetry() throws -> PMSetTelemetry {
        let settings = try active()
        let battery = PMSetOutput.battery(try run("/usr/bin/pmset", ["-g", "batt"]))
        return PMSetTelemetry(onAC: battery.onAC, batteryPct: battery.percent,
                              sleepDisabled: settings["disablesleep"].flatMap(Self.bool))
    }

    public func active() throws -> [String: Int] {
        PMSetOutput.settings(try run("/usr/bin/pmset", ["-g"]))
    }

    public func profiles() throws -> [M01PowerScope: [String: Int]] {
        PMSetOutput.profiles(try run("/usr/bin/pmset", ["-g", "custom"]))
    }

    static func bool(_ raw: Int) -> Bool? {
        switch raw { case 0: false; case 1: true; default: nil }
    }

    func readNonPower(_ key: M01RootKey) throws -> M01StateValue? {
        switch key {
        case .autoLoginUser:
            if case let .string(user)? = systemPreference("com.apple.loginwindow")["autoLoginUser"] { return .string(user) }
            return nil
        case .spotlight:
            let result = try run("/usr/bin/mdutil", ["-s", "/"])
            let lines = result.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let enabled = lines.contains("Indexing enabled.")
            let disabled = lines.contains("Indexing disabled.")
            return enabled == disabled ? nil : .bool(enabled)
        case .softwareUpdate:
            let preferences = systemPreference("com.apple.SoftwareUpdate")
            let fields = ["autoCheck": "AutomaticCheckEnabled", "autoDownload": "AutomaticDownload",
                          "criticalInstall": "CriticalUpdateInstall", "autoInstallMacOS": "AutomaticallyInstallMacOSUpdates"]
            var values: [String: M01StateValue] = [:]
            for (name, source) in fields {
                switch preferences[source] {
                case .bool(let value): values[name] = .bool(value)
                case .int(let value) where value == 0 || value == 1: values[name] = .bool(value == 1)
                default: break
                }
            }
            return values.isEmpty ? nil : .object(values)
        default: return nil
        }
    }

    func readPower(_ key: M01RootKey, scope: M01PowerScope) throws -> M01StateValue? {
        guard let argument = key.pmsetArgument else { return nil }
        return try key.powerValue(scope == .system ? active()[argument] : profiles()[scope]?[argument])
    }

    func writePower(_ key: M01RootKey, scope: M01PowerScope, value: M01StateValue) throws {
        guard let argument = key.pmsetArgument, key.valid(value),
              (key == .disableSleep) == (scope == .system) else {
            throw M01StateError.invalidValue
        }
        let literal: String = switch value {
        case .bool(let flag): flag ? "1" : "0"
        case .int(let count): String(count)
        default: throw M01StateError.invalidValue
        }
        // `disablesleep` is globally scoped; never apply profile-backed fields via `-a`.
        let arguments = [scope.selector ?? "-a", argument, literal]
        _ = try run("/usr/bin/pmset", arguments)
    }

    private static func readPreference(_ domain: String) -> [String: M01StateValue] {
        let keys: [String] = switch domain {
        case "com.apple.loginwindow": ["autoLoginUser"]
        case "com.apple.SoftwareUpdate": ["AutomaticCheckEnabled", "AutomaticDownload", "CriticalUpdateInstall", "AutomaticallyInstallMacOSUpdates"]
        default: []
        }
        var result: [String: M01StateValue] = [:]
        for key in keys {
            let value = CFPreferencesCopyValue(key as CFString, domain as CFString,
                                               kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
                ?? CFPreferencesCopyValue(key as CFString, domain as CFString,
                                          kCFPreferencesAnyUser, kCFPreferencesAnyHost)
            if let raw = value as? String { result[key] = .string(raw) }
            if let raw = value as? NSNumber {
                result[key] = CFGetTypeID(raw) == CFBooleanGetTypeID() ? .bool(raw.boolValue) : .int(raw.int64Value)
            }
        }
        return result
    }

    private static func runFixedCommand(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        let done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { throw M01StateError.backend }
        if done.wait(timeout: .now() + .milliseconds(750)) == .timedOut {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            // Give the child a bounded opportunity to exit before the caller verifies or rolls back.
            _ = done.wait(timeout: .now() + .milliseconds(250))
            throw M01StateError.backend
        }
        guard process.terminationStatus == 0 else { throw M01StateError.backend }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}
