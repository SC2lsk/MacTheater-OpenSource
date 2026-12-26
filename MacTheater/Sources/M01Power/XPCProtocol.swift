// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Security
import XPC

/// The only wire operations are the fixed state-service methods below. This wire
/// format is private to the matched client/daemon build, not an execution API.
public enum M01XPCWire {
    public static let service = "com.mactheater.daemon"
    public static let clientID = "com.mactheater.app"
    public static let version: UInt64 = 1
    public static let maxPayload = 32 * 1024
    public static let maxBatch = 64

    public enum Operation: String, Sendable {
        case samplePowerState
        case readState
        case approvedReadings
        case applyReviewed
    }

    public static func payload(in message: xpc_object_t) throws -> Data {
        var count = 0
        guard let bytes = xpc_dictionary_get_data(message, "payload", &count),
              (1...maxPayload).contains(count) else { throw M01XPCError.invalidMessage }
        return Data(bytes: bytes, count: count)
    }

    public static func setPayload(_ data: Data, in message: xpc_object_t) throws {
        guard (1...maxPayload).contains(data.count) else { throw M01XPCError.invalidMessage }
        data.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress {
                xpc_dictionary_set_data(message, "payload", base, bytes.count)
            }
        }
    }
}

public enum M01XPCError: Error, Sendable {
    case untrustedLocalSignature
    case untrustedPeer
    case unavailable
    case timeout
    case invalidMessage
}

/// Public Security API only: validate the identity bound to this exact Mach
/// message's kernel audit token. Failure to obtain that identity is a denial.
/// `SecRequirement` is created once and used only for immutable requirement checks.
public struct M01XPCIdentity: @unchecked Sendable {
    private static let hardenedRuntimeFlag: UInt32 = 0x10000 // Security CSCommon.h
    public let text: String
    private let requirement: SecRequirement

    public static func requirementText(identifier: String, teamID: String) throws -> String {
        guard identifier == M01XPCWire.clientID || identifier == M01XPCWire.service,
              teamID.utf8.count == 10,
              teamID.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else {
            throw M01XPCError.untrustedLocalSignature
        }
        // Developer ID Application leaf, issued by the Developer ID CA. A
        // matching identifier alone, an ad-hoc signature, or another team is insufficient.
        return "identifier \"\(identifier)\" and anchor apple generic and "
            + "certificate 1[field.1.2.840.113635.100.6.2.6] exists and "
            + "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
            + "certificate leaf[subject.OU] = \"\(teamID)\" and "
            + "! (entitlement[\"com.apple.security.get-task-allow\"] exists)"
    }

    public init(localID: String, peerID: String) throws {
        let flags = SecCSFlags(rawValue: 0)
        var process: SecCode?
        guard SecCodeCopySelf(flags, &process) == errSecSuccess, let process,
              let info = Self.signingInformation(process),
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              Self.isHardened(info) else {
            throw M01XPCError.untrustedLocalSignature
        }
        let local = try Self.compile(Self.requirementText(identifier: localID, teamID: team))
        guard SecCodeCheckValidity(process, flags, local) == errSecSuccess else {
            throw M01XPCError.untrustedLocalSignature
        }
        text = try Self.requirementText(identifier: peerID, teamID: team)
        requirement = try Self.compile(text)
    }

    public func accepts(_ message: xpc_object_t) -> Bool {
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY else { return false }
        let flags = SecCSFlags(rawValue: 0)
        var sender: SecCode?
        guard SecCodeCreateWithXPCMessage(message, flags, &sender) == errSecSuccess,
              let sender else { return false }
        guard SecCodeCheckValidity(sender, flags, requirement) == errSecSuccess,
              let info = Self.signingInformation(sender) else { return false }
        return Self.isHardened(info)
    }

    private static func signingInformation(_ process: SecCode) -> [String: Any]? {
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopyStaticCode(process, SecCSFlags(rawValue: 0), &staticCode) == errSecSuccess,
              let staticCode,
              SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess else { return nil }
        return info as? [String: Any]
    }

    private static func isHardened(_ info: [String: Any]) -> Bool {
        guard let flags = info[kSecCodeInfoFlags as String] as? NSNumber else { return false }
        return flags.uint32Value & Self.hardenedRuntimeFlag != 0
    }

    private static func compile(_ text: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(rawValue: 0), &requirement) == errSecSuccess,
              let requirement else { throw M01XPCError.untrustedLocalSignature }
        return requirement
    }
}
