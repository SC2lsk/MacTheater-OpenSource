// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Security

/// Non-secret description of the app-private self-signed TLS identity. The PKCS#12 and its
/// random file password live in separate 0600 files beside this metadata; neither secret is
/// written here, logged, or exported. Nothing is stored in a keychain.
public struct SelfSignedCertificateMetadata: Codable, Equatable, Sendable {
    /// Schema 3 stores a PKCS#12 file and imports it into process memory only.
    /// Schema 1 and 2 stored the same key in a file keychain, which makes macOS ask for a
    /// password the user was never shown. Those files are replaced, not opened.
    public static let currentSchemaVersion = 3

    public let schemaVersion: Int
    /// Normalized lowercase hostname covered by the leaf SAN (DNS name or IPv4 address).
    public let host: String
    /// SHA-256 of the DER-encoded leaf certificate (same value as `RemoteIdentity.id`).
    public let certificateSHA256: String
    public let createdAt: Date
    public let notAfter: Date
    /// Basenames inside the store directory; validated before use (never a path).
    public let identityFile: String
    public let passwordFile: String

    public init(schemaVersion: Int = SelfSignedCertificateMetadata.currentSchemaVersion,
                host: String, certificateSHA256: String, createdAt: Date, notAfter: Date,
                identityFile: String, passwordFile: String) {
        self.schemaVersion = schemaVersion
        self.host = host
        self.certificateSHA256 = certificateSHA256
        self.createdAt = createdAt
        self.notAfter = notAfter
        self.identityFile = identityFile
        self.passwordFile = passwordFile
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, host, certificateSHA256, createdAt, notAfter
        case identityFile, passwordFile, keychainFile
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        host = try container.decode(String.self, forKey: .host)
        certificateSHA256 = try container.decode(String.self, forKey: .certificateSHA256)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        notAfter = try container.decode(Date.self, forKey: .notAfter)
        passwordFile = try container.decode(String.self, forKey: .passwordFile)
        if let file = try container.decodeIfPresent(String.self, forKey: .identityFile) {
            identityFile = file
        } else if let legacy = try container.decodeIfPresent(String.self, forKey: .keychainFile) {
            identityFile = legacy
        } else {
            throw DecodingError.dataCorruptedError(forKey: .identityFile, in: container, debugDescription: "missing identity file")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(host, forKey: .host)
        try container.encode(certificateSHA256, forKey: .certificateSHA256)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(notAfter, forKey: .notAfter)
        try container.encode(identityFile, forKey: .identityFile)
        try container.encode(passwordFile, forKey: .passwordFile)
    }
}

/// A stored identity that passed the same hostname/validity checks used to start TLS.
public struct StoredSelfSignedIdentity {
    public let host: String
    public let identity: RemoteIdentity
    public let metadata: SelfSignedCertificateMetadata
}

/// Human-readable failures of the automatic certificate feature. Error text never contains key
/// material or the random file password.
public enum SelfSignedIdentityError: LocalizedError, Sendable {
    case invalidHost
    case hostnameUnavailable
    case generationFailed(String)
    case storageFailed(String)
    case keychainFailed(String)
    case metadataInvalid
    case certificateInvalid(String)

    public var errorDescription: String? {
        switch self {
        case .invalidHost:
            return "主机名无效：请填写这台 Mac 在局域网中的主机名（例如 my-mac.local），不要包含协议、端口或路径。"
        case .hostnameUnavailable:
            return "无法自动确定本机主机名。请手动填写手机可访问的主机名后重试。"
        case .generationFailed(let detail):
            return detail.isEmpty ? "无法生成自签名证书，请稍后重试。" : "无法生成自签名证书：\(detail)"
        case .storageFailed(let detail):
            return detail.isEmpty ? "无法保存自签名证书，请检查应用数据目录权限。" : "无法保存自签名证书：\(detail)"
        case .keychainFailed(let detail):
            return detail.isEmpty ? "无法读取已保存的自签名证书。" : "无法读取已保存的自签名证书：\(detail)"
        case .metadataInvalid:
            return "已保存的证书信息不完整或已损坏，将重新生成自签名证书。"
        case .certificateInvalid(let detail):
            return detail.isEmpty ? "自签名证书与主机名不匹配或已过期。" : "自签名证书不可用：\(detail)"
        }
    }
}

/// Generates and persists one app-private self-signed TLS identity using `/usr/bin/openssl`.
/// The PKCS#12 stays in `directory` and is imported into process memory only
/// (`kSecImportToMemoryOnly`). No keychain is created, opened, or added to the search list,
/// and the system trust store is never touched.
///
/// Layout (directory 0700):
///   metadata.json                 non-secret host / SHA-256 / notAfter / file names (0600)
///   identity-<uuid>.p12           leaf certificate + private key (0600)
///   password-<uuid>.txt           random PKCS#12 password (0600); only this process reads it
///   .work-<uuid>/                 short-lived openssl inputs (0700, deleted in defer)
///
/// Callers should serialize calls (the service uses this from MainActor). `now` is injectable so
/// renewal/expiry logic can be tested deterministically; certificate validation itself always
/// uses Security's real clock.
public struct SelfSignedIdentityStore {
    /// Certificate lifetime requested from openssl.
    public static let validityDays = 365
    /// Regenerate instead of reusing when fewer than 30 days remain.
    public static let renewalMargin: TimeInterval = 30 * 24 * 60 * 60

    /// Non-secret manifest filename inside the store directory.
    public static let metadataFileName = "metadata.json"
    private static let opensslPath = "/usr/bin/openssl"
    private static let scutilPath = "/usr/sbin/scutil"
    private static let pkcs12PasswordVariable = "MT_P12_PASS"

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: - Public API

    /// Normalizes a user-entered host (trim, lowercase, strip trailing dots) and applies the exact
    /// `RemoteOrigin` rules used for the secure authority. Throws `.invalidHost` otherwise.
    public static func normalizeHost(_ raw: String) throws -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { throw SelfSignedIdentityError.invalidHost }
        do {
            return try RemoteOrigin(host: host, port: 443).host
        } catch {
            throw SelfSignedIdentityError.invalidHost
        }
    }

    /// Best-effort local hostname for the UI default. Prefers the Bonjour `LocalHostName` +
    /// `.local` (what a phone on the same LAN can resolve), then falls back to
    /// `ProcessInfo.hostName`. Returns nil when neither yields a valid `RemoteOrigin` host, so the
    /// UI can keep the editable field empty and let the user type one.
    public static func suggestedHostname() -> String? {
        if let bonjour = localHostName() { return bonjour }
        let processHost = ProcessInfo.processInfo.hostName
        if let normalized = try? normalizeHost(processHost) { return normalized }
        return nil
    }

    /// Reuses a matching, sufficiently fresh stored identity; otherwise writes a new PKCS#12
    /// and certificate for `host`. Changing the host always regenerates (and cleans old files).
    /// `now` is compared with the stored notAfter; returning an identity also means the endpoint
    /// hostname/validity evaluation passed against the real clock.
    @discardableResult
    public func ensure(host rawHost: String, now: Date = Date()) throws -> RemoteIdentity {
        let host = try Self.normalizeHost(rawHost)
        try prepareDirectory()
        cleanupStaleWorkDirectories()
        if let metadata = try? readMetadata(),
           metadata.host == host,
           now < metadata.notAfter.addingTimeInterval(-Self.renewalMargin),
           let loaded = try? loadVerified(metadata: metadata) {
            return loaded.identity
        }
        return try generate(host: host, now: now)
    }

    /// Read-only load of the stored identity. Returns nil when no metadata exists, when the
    /// optional host differs, or when metadata says it is expired. Corrupt/inconsistent storage is
    /// reported as a readable error instead of being silently accepted.
    public func load(host: String? = nil, now: Date = Date()) throws -> RemoteIdentity? {
        guard let stored = try existing(now: now) else { return nil }
        if let host {
            let normalized = try Self.normalizeHost(host)
            guard normalized == stored.host else { return nil }
        }
        return stored.identity
    }

    /// Read-only load of any unexpired stored identity (its own host). Does not generate or renew.
    public func existing(now: Date = Date()) throws -> StoredSelfSignedIdentity? {
        guard let metadata = try readMetadata() else { return nil }
        guard metadata.notAfter > now else { return nil }
        return try loadVerified(metadata: metadata)
    }

    /// The non-secret metadata currently on disk (nil when no certificate has been generated).
    public func metadata() throws -> SelfSignedCertificateMetadata? {
        try readMetadata()
    }

    /// Hostname of a stored identity written before file-only storage (schema older than
    /// `currentSchemaVersion`, including the keychain schemas). Nil when there is no metadata,
    /// the host is unusable, or the file is already current. Callers replace that identity
    /// instead of opening it.
    public func legacyHost() -> String? {
        let url = directory.appendingPathComponent(Self.metadataFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let metadata = try? decoder.decode(SelfSignedCertificateMetadata.self, from: data),
              metadata.schemaVersion > 0,
              metadata.schemaVersion < SelfSignedCertificateMetadata.currentSchemaVersion,
              let host = try? Self.normalizeHost(metadata.host) else { return nil }
        return host
    }

    // MARK: - Read / validate

    private func readMetadata() throws -> SelfSignedCertificateMetadata? {
        let url = directory.appendingPathComponent(Self.metadataFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { throw SelfSignedIdentityError.metadataInvalid }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let metadata = try? decoder.decode(SelfSignedCertificateMetadata.self, from: data) else {
            throw SelfSignedIdentityError.metadataInvalid
        }
        try Self.validate(metadata)
        return metadata
    }

    private static func validate(_ metadata: SelfSignedCertificateMetadata) throws {
        guard metadata.schemaVersion == SelfSignedCertificateMetadata.currentSchemaVersion,
              metadata.host == (try? normalizeHost(metadata.host)),
              metadata.certificateSHA256.count == 64,
              metadata.certificateSHA256.allSatisfy({ $0.isHexDigit }),
              isSafeStoredName(metadata.identityFile, prefix: "identity-", suffix: ".p12"),
              isSafeStoredName(metadata.passwordFile, prefix: "password-", suffix: ".txt")
        else { throw SelfSignedIdentityError.metadataInvalid }
    }

    /// File names come from a writable metadata file: only accept a single basename with the
    /// exact prefix/suffix we generate so a tampered metadata file cannot point outside `directory`.
    private static func isSafeStoredName(_ name: String, prefix: String, suffix: String) -> Bool {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return false }
        return !name.contains("/") && !name.contains("\\") && !name.contains("..") && name == URL(fileURLWithPath: name).lastPathComponent
    }

    private func loadVerified(metadata: SelfSignedCertificateMetadata) throws -> StoredSelfSignedIdentity {
        let identity = try openIdentity(metadata: metadata)
        guard identity.isSelfSigned else {
            throw SelfSignedIdentityError.certificateInvalid("保存的证书不是自签名证书。")
        }
        try validateEndpoint(host: metadata.host, identity: identity)
        cleanupOrphans(keeping: metadata)
        return StoredSelfSignedIdentity(host: metadata.host, identity: identity, metadata: metadata)
    }

    private func validateEndpoint(host: String, identity: RemoteIdentity) throws {
        do {
            let origin = try RemoteOrigin(host: host, port: 443)
            _ = try SecureRemoteEndpoint(origin: origin, identity: identity).parameters()
        } catch {
            throw SelfSignedIdentityError.certificateInvalid("证书与主机名 \(host) 不匹配，或证书已过期。")
        }
    }

    /// Reads the stored PKCS#12 into this process only. The identity is not written to any keychain.
    private func openIdentity(metadata: SelfSignedCertificateMetadata) throws -> RemoteIdentity {
        let manager = FileManager.default
        let identityURL = directory.appendingPathComponent(metadata.identityFile)
        let passwordURL = directory.appendingPathComponent(metadata.passwordFile)
        guard manager.fileExists(atPath: identityURL.path), manager.fileExists(atPath: passwordURL.path) else {
            throw SelfSignedIdentityError.keychainFailed("已保存的证书文件缺失。")
        }
        guard let passwordData = try? Data(contentsOf: passwordURL),
              let password = String(data: passwordData, encoding: .utf8),
              !password.isEmpty else {
            throw SelfSignedIdentityError.keychainFailed("证书口令文件不可读。")
        }
        let p12: Data
        do { p12 = try Data(contentsOf: identityURL) }
        catch { throw SelfSignedIdentityError.keychainFailed("已保存的证书文件不可读。") }
        let identity = try importPKCS12Data(p12, password: password)
        guard Self.sha256Hex(of: identity.certificate) == metadata.certificateSHA256 else {
            throw SelfSignedIdentityError.keychainFailed("已保存的证书与记录不一致。")
        }
        return identity
    }

    // MARK: - Directory / permissions

    @discardableResult
    private func prepareDirectory() throws -> URL {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw SelfSignedIdentityError.storageFailed("证书目录位置被同名文件占用。")
            }
        } else {
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            } catch {
                throw SelfSignedIdentityError.storageFailed("无法创建应用私有证书目录。")
            }
        }
        try setPermissions(directory, 0o700, failure: "无法设置应用私有证书目录权限。")
        return directory
    }

    private func setPermissions(_ url: URL, _ mode: Int, failure: String) throws {
        do {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        } catch {
            throw SelfSignedIdentityError.storageFailed(failure)
        }
    }

    private func writePrivateFile(_ data: Data, to url: URL) throws {
        let created = FileManager.default.createFile(atPath: url.path, contents: data,
                                                     attributes: [.posixPermissions: 0o600])
        guard created else {
            throw SelfSignedIdentityError.storageFailed("无法写入应用私有证书文件。")
        }
        try setPermissions(url, 0o600, failure: "无法设置应用私有证书文件权限。")
    }

    private func writeMetadata(_ metadata: SelfSignedCertificateMetadata) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do { data = try encoder.encode(metadata) }
        catch { throw SelfSignedIdentityError.storageFailed("无法编码证书元数据。") }
        let url = directory.appendingPathComponent(Self.metadataFileName)
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw SelfSignedIdentityError.storageFailed("无法保存证书元数据。")
        }
    }

    /// Removes previous certificates, passwords, work dirs, and any leftover keychain files after
    /// a new metadata file has been committed.
    private func cleanupOrphans(keeping metadata: SelfSignedCertificateMetadata) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return }
        let keep: Set<String> = [Self.metadataFileName, metadata.identityFile, metadata.passwordFile]
        for name in names where !keep.contains(name) {
            let oldIdentity = name.hasPrefix("identity-") && (name.hasSuffix(".p12") || name.hasSuffix(".keychain-db"))
            let oldPassword = name.hasPrefix("password-") && name.hasSuffix(".txt")
            let oldWork = name.hasPrefix(".work-")
            let oldTemporaryMetadata = name.hasPrefix(".metadata-")
            let oldKeychainLock = name.hasPrefix(".fl") || name.hasSuffix(".keychain-db")
            if oldIdentity || oldPassword || oldWork || oldTemporaryMetadata || oldKeychainLock {
                try? manager.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    private func cleanupStaleWorkDirectories() {
        let manager = FileManager.default
        guard let urls = try? manager.contentsOfDirectory(at: directory,
                                                          includingPropertiesForKeys: [.contentModificationDateKey],
                                                          options: []) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for url in urls where url.lastPathComponent.hasPrefix(".work-") {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = values?.contentModificationDate, modified < cutoff {
                try? manager.removeItem(at: url)
            }
        }
    }

    // MARK: - Generation

    private func generate(host: String, now: Date) throws -> RemoteIdentity {
        let manager = FileManager.default
        try prepareDirectory()
        cleanupStaleWorkDirectories()

        let identifier = UUID().uuidString.lowercased()
        let identityName = "identity-\(identifier).p12"
        let passwordName = "password-\(identifier).txt"
        let identityURL = directory.appendingPathComponent(identityName)
        let passwordURL = directory.appendingPathComponent(passwordName)
        let workURL = directory.appendingPathComponent(".work-\(identifier)", isDirectory: true)
        let keyURL = workURL.appendingPathComponent("key.pem")
        let certificateURL = workURL.appendingPathComponent("cert.pem")
        let pkcs12URL = workURL.appendingPathComponent("identity.p12")
        var committed = false

        defer {
            try? manager.removeItem(at: workURL)
            if !committed {
                try? manager.removeItem(at: identityURL)
                try? manager.removeItem(at: passwordURL)
            }
        }

        do {
            try manager.createDirectory(at: workURL, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        } catch {
            throw SelfSignedIdentityError.storageFailed("无法创建临时证书目录。")
        }
        try setPermissions(workURL, 0o700, failure: "无法设置临时证书目录权限。")

        // 1. Self-signed leaf: RSA 2048, SHA-256 signature, serverAuth EKU, CA:FALSE, SAN = host.
        //    For an IPv4 literal the SAN must be an IP entry (SecPolicyCreateSSL matches it as an
        //    IP address); otherwise it is a DNS entry.
        let subjectAltName = Self.isIPv4Literal(host) ? "IP:\(host)" : "DNS:\(host)"
        let commonName = host.utf8.count <= 64 ? host : "MacTheater Self-Signed"
        let requestArguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyURL.path, "-out", certificateURL.path,
            "-days", String(Self.validityDays),
            "-subj", "/CN=\(commonName)",
            "-addext", "subjectAltName=\(subjectAltName)",
            "-addext", "basicConstraints=critical,CA:FALSE",
            "-addext", "keyUsage=critical,digitalSignature,keyEncipherment",
            "-addext", "extendedKeyUsage=serverAuth",
        ]
        try runOpenSSL(requestArguments, workingDirectory: workURL, phase: "生成密钥与证书")
        guard manager.fileExists(atPath: keyURL.path), manager.fileExists(atPath: certificateURL.path) else {
            throw SelfSignedIdentityError.generationFailed("openssl 未生成证书文件。")
        }
        try setPermissions(keyURL, 0o600, failure: "无法保护临时私钥文件。")
        try setPermissions(certificateURL, 0o600, failure: "无法保护临时证书文件。")

        // 2. Random per-generation file password. It is passed to openssl only through an
        //    environment variable (never argv), written only to a 0600 file, and never logged.
        let password = try Self.randomPassword()
        try writePrivateFile(Data(password.utf8), to: passwordURL)

        // 3. Encrypt the ephemeral key+cert into PKCS#12 for import. Temp files are deleted below.
        try runOpenSSL([
            "pkcs12", "-export", "-out", pkcs12URL.path,
            "-inkey", keyURL.path, "-in", certificateURL.path,
            "-passout", "env:\(Self.pkcs12PasswordVariable)",
            "-name", "MacTheater Self-Signed",
        ], workingDirectory: workURL, extraEnvironment: [Self.pkcs12PasswordVariable: password],
           redacting: [password], phase: "封装临时证书")
        guard manager.fileExists(atPath: pkcs12URL.path) else {
            throw SelfSignedIdentityError.generationFailed("openssl 未生成临时证书包。")
        }
        try setPermissions(pkcs12URL, 0o600, failure: "无法保护临时证书包。")

        // 4. Keep the PKCS#12 as the stored identity and import it into this process only.
        let p12: Data
        do { p12 = try Data(contentsOf: pkcs12URL) }
        catch { throw SelfSignedIdentityError.storageFailed("无法读取临时证书包。") }
        try writePrivateFile(p12, to: identityURL)
        let identity = try importPKCS12Data(p12, password: password)
        guard identity.isSelfSigned else {
            throw SelfSignedIdentityError.generationFailed("生成的身份不是自签名证书。")
        }

        // 5. Build non-secret metadata from the actual certificate. Validate before committing the
        //    manifest so a certificate that cannot satisfy the endpoint policy never becomes live.
        let notAfter = Self.certificateNotAfter(identity.certificate)
            ?? now.addingTimeInterval(TimeInterval(Self.validityDays) * 24 * 60 * 60)
        let metadata = SelfSignedCertificateMetadata(
            host: host,
            certificateSHA256: identity.id,
            createdAt: now,
            notAfter: notAfter,
            identityFile: identityName,
            passwordFile: passwordName)
        try validateEndpoint(host: host, identity: identity)
        try writeMetadata(metadata)
        committed = true
        cleanupOrphans(keeping: metadata)
        return identity
    }

    /// Imports a PKCS#12 into this process and nowhere else. macOS 15+ `kSecImportToMemoryOnly`
    /// keeps the private key out of every keychain, so using it for TLS cannot raise a keychain
    /// password dialog.
    private func importPKCS12Data(_ p12: Data, password: String) throws -> RemoteIdentity {
        guard #available(macOS 15, *) else {
            throw SelfSignedIdentityError.storageFailed("保存证书需要 macOS 15 或更新的系统。")
        }
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: password,
            kSecImportToMemoryOnly as String: true,
        ]
        var itemsRef: CFArray?
        let importStatus = SecPKCS12Import(p12 as CFData, options as CFDictionary, &itemsRef)
        guard importStatus == errSecSuccess, let items = itemsRef as? [[String: Any]] else {
            throw SelfSignedIdentityError.keychainFailed("无法读取自签名证书（错误 \(importStatus)）。")
        }
        for item in items {
            guard let raw = item[kSecImportItemIdentity as String],
                  CFGetTypeID(raw as CFTypeRef) == SecIdentityGetTypeID() else { continue }
            let secIdentity = raw as! SecIdentity
            var leaf: SecCertificate?
            guard SecIdentityCopyCertificate(secIdentity, &leaf) == errSecSuccess, let leaf else { continue }
            return Self.remoteIdentity(identity: secIdentity, certificate: leaf)
        }
        throw SelfSignedIdentityError.keychainFailed("证书包里没有可用的身份。")
    }

    private func runOpenSSL(_ arguments: [String], workingDirectory: URL,
                            extraEnvironment: [String: String] = [:], redacting: [String] = [],
                            phase: String) throws {
        guard FileManager.default.isExecutableFile(atPath: Self.opensslPath) else {
            throw SelfSignedIdentityError.generationFailed("系统未提供 /usr/bin/openssl。")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.opensslPath)
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in extraEnvironment { environment[key] = value }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        do { try process.run() }
        catch { throw SelfSignedIdentityError.generationFailed("无法启动系统 openssl。") }
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            var detail = Self.opensslSummary(errorData)
            for secret in redacting where !secret.isEmpty {
                detail = detail.replacingOccurrences(of: secret, with: "<redacted>")
            }
            if detail.isEmpty { detail = "openssl 退出码 \(process.terminationStatus)" }
            throw SelfSignedIdentityError.generationFailed("\(phase)失败（\(detail)）。")
        }
    }

    // MARK: - Small helpers

    private static func localHostName() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: scutilPath)
        process.arguments = ["--get", "LocalHostName"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0,
              let raw = String(data: data, encoding: .utf8) else { return nil }
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty else { return nil }
        if !name.contains(".") { name += ".local" }
        return try? normalizeHost(name)
    }

    private static func randomPassword() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw SelfSignedIdentityError.generationFailed("无法生成随机证书口令。")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(of certificate: SecCertificate) -> String {
        let data = SecCertificateCopyData(certificate) as Data
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func remoteIdentity(identity: SecIdentity, certificate: SecCertificate) -> RemoteIdentity {
        let title = SecCertificateCopySubjectSummary(certificate) as String? ?? "证书"
        return RemoteIdentity(id: sha256Hex(of: certificate), title: title,
                              identity: identity, certificate: certificate)
    }

    /// Reads the real Not Valid After date from the leaf (seconds since 2001 in the property-list
    /// representation); falls back to `now + 365d` in the caller if a future OS changes this.
    private static func certificateNotAfter(_ certificate: SecCertificate) -> Date? {
        guard let values = SecCertificateCopyValues(certificate, [kSecOIDX509V1ValidityNotAfter] as CFArray, nil) as? [String: Any],
              let entry = values[kSecOIDX509V1ValidityNotAfter as String] as? [String: Any],
              let number = entry[kSecPropertyKeyValue as String] as? NSNumber else { return nil }
        return Date(timeIntervalSinceReferenceDate: number.doubleValue)
    }

    private static func isIPv4Literal(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.count <= 3, let value = Int(part), (0...255).contains(value) else { return false }
            return true
        }
    }

    private static func opensslSummary(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let summary = lines.suffix(2).joined(separator: " ")
        return String(summary.prefix(240))
    }
}
