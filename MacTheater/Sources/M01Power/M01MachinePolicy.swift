// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin
import IOKit

/// Per-machine PM release artifact, never accepted from an XPC request or app preferences.
public struct M01MachinePolicy: Codable, Equatable, Sendable {
    public let version: Int
    public let baselineSHA256: String // raw S0.json bytes, lowercase hex
    public let hostHash: String // sha256:<hex> of this machine's platform serial
    public let expires: Date // JSONDecoder.iso8601
    public let approvals: [M01PowerWriteApproval]

    public func validate(baseline: Data, host: String, now: Date = Date()) throws {
        let digest = SHA256.hash(data: baseline).map { String(format: "%02x", $0) }.joined()
        guard version == 1, expires > now, baselineSHA256 == digest, hostHash == host,
              !approvals.isEmpty, approvals.count <= 15,
              let json = try JSONSerialization.jsonObject(with: baseline) as? [String: Any],
              let metadata = json["host"] as? [String: Any], metadata["serialHash"] as? String == host,
              json["stage"] as? String == "S0" else { throw M01StateError.denied }
        var seen = Set<String>()
        for grant in approvals {
            guard let key = M01RootKey(rawValue: grant.key), key.pmsetArgument != nil,
                  (key == .disableSleep) == (grant.scope == .system), key.valid(grant.original), key.valid(grant.target),
                  grant.original != grant.target, seen.insert(grant.key + ":" + grant.scope.rawValue).inserted else {
                throw M01StateError.denied
            }
        }
    }

    /// Traverse using anchored descriptors. Never follow symlinks or trust group/world-writable ancestors.
    /// Release operations stage the reviewed files outside of this app. A missing grant means read-only.
    public static func installed() throws -> Self {
        var dir = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dir >= 0 else { throw M01StateError.denied }
        defer { close(dir) }
        for part in ["Library", "PrivilegedHelperTools", "com.mactheater.power-policy"] {
            let next = openat(dir, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw M01StateError.denied }
            close(dir); dir = next
            var st = stat(); guard fstat(dir, &st) == 0, st.st_uid == 0, st.st_mode & 0o022 == 0 else { throw M01StateError.denied }
        }
        func load(_ name: String, max: Int) throws -> Data {
            let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw M01StateError.denied }; defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_uid == 0, st.st_mode & 0o022 == 0,
                  st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_size > 0, st.st_size <= max else { throw M01StateError.denied }
            var bytes = [UInt8](repeating: 0, count: Int(st.st_size) + 1)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count == st.st_size else { throw M01StateError.denied }
            return Data(bytes.prefix(count))
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let policy = try decoder.decode(Self.self, from: load("approval.json", max: 16_384))
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { throw M01StateError.denied }; defer { IOObjectRelease(service) }
        guard let serial = IORegistryEntryCreateCFProperty(service, kIOPlatformSerialNumberKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String, !serial.isEmpty else { throw M01StateError.denied }
        try policy.validate(baseline: load("S0.json", max: 2_097_152), host: "sha256:" + SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined())
        return policy
    }
}

public struct M01ReviewedPowerChange: Codable, Sendable {
    public let journalID: UUID
    public let nonce: UUID
    public let baselineSHA256: String
    public let grant: M01PowerWriteApproval
    public let from: M01StateValue
    public let to: M01StateValue

    public init(journalID: UUID, nonce: UUID, baselineSHA256: String, grant: M01PowerWriteApproval, from: M01StateValue, to: M01StateValue) {
        self.nonce = nonce; self.journalID = journalID; self.baselineSHA256 = baselineSHA256; self.grant = grant; self.from = from; self.to = to
    }
}

public struct M01ScopedReading: Codable, Sendable, Equatable {
    public let nonce: UUID
    public let baselineSHA256: String?
    public let grant: M01PowerWriteApproval
    public let actual: M01StateValue?
}
