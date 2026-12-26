// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import CryptoKit
import Foundation

/// One explicitly paired phone. The bearer secret is never stored: only its SHA-256.
public struct CinemaRemoteDevice: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public let tokenSHA256: String
    public let pairedAt: Date
    public var lastSeenAt: Date
    public var enabled: Bool
    /// Per-phone preference. It does not change the Mac's own mute state.
    public var muted: Bool
    // Nil is a legacy HTTP pairing. It must never become a secure pairing by migration.
    public internal(set) var secureAuthority: String?
    public internal(set) var aiAllowed: Bool?
    public internal(set) var approvalAllowed: Bool?
    public var allowsAI: Bool { enabled && secureAuthority != nil && aiAllowed == true }
    public var allowsApproval: Bool { allowsAI && approvalAllowed == true }

    /// A verified secure pairing receives the complete phone permission set automatically;
    /// there is no per-device manual AI/approval switch anymore. Legacy insecure (no
    /// secureAuthority) devices must remain harmless and are never upgraded by this method.
    mutating func grantAllSecurePermissions() {
        guard secureAuthority != nil else { return }
        aiAllowed = true
        approvalAllowed = true
    }

    public init(id: UUID = UUID(), name: String, tokenSHA256: String,
                pairedAt: Date = Date(), lastSeenAt: Date = Date(),
                enabled: Bool = true, muted: Bool = false) {
        self.id = id; self.name = name; self.tokenSHA256 = tokenSHA256
        self.pairedAt = pairedAt; self.lastSeenAt = lastSeenAt
        self.enabled = enabled; self.muted = muted
    }
}

public struct CinemaRemoteSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var port: UInt16
    public var macMuted: Bool
    /// HTTPS is the default. Phone microphone capture needs a secure browser context, so
    /// plaintext HTTP is only an explicit opt-out and disables the phone's voice controls.
    public var tlsRequired: Bool
    /// Whether `tlsRequired` records a deliberate choice. Older stores had no such marker:
    /// 1.5.0.24/.25 wrote `tlsRequired=false` for upgrades and fresh installs without asking.
    public var tlsChoiceMade: Bool

    public init(enabled: Bool = false, port: UInt16 = 47808, macMuted: Bool = false,
                tlsRequired: Bool = true, tlsChoiceMade: Bool = false) {
        self.enabled = enabled; self.port = port; self.macMuted = macMuted
        self.tlsRequired = tlsRequired; self.tlsChoiceMade = tlsChoiceMade
    }

    enum CodingKeys: String, CodingKey { case enabled, port, macMuted, tlsRequired, tlsChoiceMade }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? 47808
        macMuted = try container.decodeIfPresent(Bool.self, forKey: .macMuted) ?? false
        let storedTLSRequired = try container.decodeIfPresent(Bool.self, forKey: .tlsRequired) ?? true
        let choiceMade = try container.decodeIfPresent(Bool.self, forKey: .tlsChoiceMade) ?? false
        // 1.5.0.23 stores had no tlsRequired field and always used HTTPS. 1.5.0.24/.25
        // introduced the field with a plaintext default and also wrote it for upgrades where
        // the user never chose. Restore HTTPS for all of those stores; a deliberate
        // plaintext opt-out is recorded by setRequiresTLS(false) together with this marker.
        tlsRequired = choiceMade ? storedTLSRequired : true
        tlsChoiceMade = choiceMade
    }
}

public struct CinemaRemoteStoreData: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var settings: CinemaRemoteSettings
    public var devices: [CinemaRemoteDevice]

    public init(schemaVersion: Int = 1, settings: CinemaRemoteSettings = CinemaRemoteSettings(),
                devices: [CinemaRemoteDevice] = []) {
        self.schemaVersion = schemaVersion; self.settings = settings; self.devices = devices
    }

    public static func tokenDigest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Small, atomic JSON store. Construction performs no I/O; loading is explicit so a corrupt
/// store can be reported rather than silently replacing the user's pairings.
@MainActor
public final class CinemaRemoteStore: ObservableObject {
    @Published public private(set) var value: CinemaRemoteStoreData
    public let fileURL: URL

    public init(fileURL: URL? = nil) throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTheater", isDirectory: true)
        self.fileURL = fileURL ?? ProcessInfo.processInfo.environment["MT_REMOTE_FILE"].map {
            URL(fileURLWithPath: $0, isDirectory: false)
        } ?? root.appendingPathComponent("remote/store.json")
        if FileManager.default.fileExists(atPath: self.fileURL.path) {
            let data = try Data(contentsOf: self.fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                let container = try decoder.singleValueContainer()
                if let seconds = try? container.decode(Double.self) {
                    return Date(timeIntervalSinceReferenceDate: seconds)
                }
                let text = try container.decode(String.self)
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = fractional.date(from: text) { return date }
                let whole = ISO8601DateFormatter()
                whole.formatOptions = [.withInternetDateTime]
                if let date = whole.date(from: text) { return date }
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported remote date")
            }
            let decoded = try decoder.decode(CinemaRemoteStoreData.self, from: data)
            guard decoded.schemaVersion == 1 else {
                throw CinemaRemoteError.unsupportedStore(decoded.schemaVersion)
            }
            self.value = decoded
        } else {
            self.value = CinemaRemoteStoreData()
        }
    }

    public func update(_ change: (inout CinemaRemoteStoreData) -> Void) throws {
        var next = value
        change(&next)
        try save(next)
        value = next
    }

    private func save(_ next: CinemaRemoteStoreData) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: fileURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700],
                                  ofItemAtPath: fileURL.deletingLastPathComponent().path)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(next)
        let temporary = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".store-\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: .withoutOverwriting)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            if manager.fileExists(atPath: fileURL.path) {
                _ = try manager.replaceItemAt(fileURL, withItemAt: temporary)
            } else {
                try manager.moveItem(at: temporary, to: fileURL)
            }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            try? manager.removeItem(at: temporary)
            throw CinemaRemoteError.storageUnavailable
        }
    }
}

public enum CinemaRemoteError: LocalizedError, Sendable {
    case invalidRequest, unauthorized, rateLimited, unsupportedStore(Int), storageUnavailable,
          listenFailed, captureUnavailable, deviceNotFound, certificateRequired

    public var errorDescription: String? {
        switch self {
        case .invalidRequest: return "远程请求无效"
        case .unauthorized: return "设备未配对或授权已撤销"
        case .rateLimited: return "操作过于频繁，请稍后重试"
        case .unsupportedStore(let version): return "远程配置版本不支持：\(version)"
        case .storageUnavailable: return "远程配置无法安全保存"
        case .listenFailed: return "远程服务无法监听端口"
        case .captureUnavailable: return "当前无法取得影院画面"
        case .deviceNotFound: return "配对设备不存在"
        case .certificateRequired: return "未能配置 HTTPS 证书：请在「手机遥控」页一键生成自签名证书（只保存在本机应用目录，不使用钥匙串）。"
        }
    }
}
