// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import Network
import Security
import Testing
@testable import M14Ops

// Automatic self-signed TLS certificate: generation through /usr/bin/openssl, persistence as a
// PKCS#12 file imported only into memory, metadata/renewal rules, hostname/expiry-aware endpoint validation,
// loopback HTTPS listener wiring and the pairing-card auto-start path.
//
// Every test works in a unique temporary directory and a kernel-assigned loopback port; the real
// app support directory, system trust store, Keychain and 47808/48808 ports are never touched.

// MARK: - Helpers

private func selfSignedTempDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("self-signed-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return directory
}

private func selfSignedSAN(of certificate: SecCertificate) -> [(label: String, value: String)] {
    guard let values = SecCertificateCopyValues(certificate, [kSecOIDSubjectAltName] as CFArray, nil) as? [String: Any],
          let entry = values[kSecOIDSubjectAltName as String] as? [String: Any],
          let items = entry[kSecPropertyKeyValue as String] as? [[String: Any]] else { return [] }
    return items.compactMap { item in
        guard let label = item[kSecPropertyKeyLabel as String] as? String,
              let value = item[kSecPropertyKeyValue as String] as? String,
              label != "Critical" else { return nil }
        return (label, value)
    }
}

private func selfSignedPermissions(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

private func writeSelfSignedMetadata(_ metadata: SelfSignedCertificateMetadata, to directory: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(metadata).write(
        to: directory.appendingPathComponent(SelfSignedIdentityStore.metadataFileName), options: .atomic)
}

/// Ask the kernel for an unused loopback port instead of guessing in the ephemeral range.
private func selfSignedFreePort() -> UInt16? {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else { return nil }
    var assigned = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &assigned) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
    }
    guard named == 0 else { return nil }
    return UInt16(bigEndian: assigned.sin_port)
}

/// One-shot handshake result. Network delivers state updates on another queue.
private final class SelfSignedHandshake: @unchecked Sendable {
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var finished = false
    private var succeeded = false
    private var connection: NWConnection?

    init() { group.enter() }

    func attach(_ connection: NWConnection) { self.connection = connection }

    func finish(_ success: Bool) {
        lock.lock()
        let first = !finished
        finished = true
        if success { succeeded = true }
        lock.unlock()
        guard first else { return }
        connection?.cancel()
        group.leave()
    }

    func wait() -> Bool {
        if group.wait(timeout: .now() + 5) == .timedOut { finish(false) }
        lock.lock()
        defer { lock.unlock() }
        return succeeded
    }
}

/// Connect to a loopback TLS listener and finish the handshake. The identity was imported
/// from the app-private PKCS#12 into process memory only, so the handshake must succeed
/// without touching any Keychain or showing a password dialog.
///
/// The wait runs off the main actor. `CinemaRemoteService` accepts the socket on the main
/// actor, so blocking there would stall the handshake until the timeout.
private func selfSignedHandshakeSucceeds(port: UInt16) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: selfSignedHandshakeSucceedsBlocking(port: port))
        }
    }
}

private func selfSignedHandshakeSucceedsBlocking(port: UInt16) -> Bool {
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
        complete(true)
    }, DispatchQueue.global())
    guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return false }
    let handshake = SelfSignedHandshake()
    let connection = NWConnection(host: .ipv4(.loopback), port: endpointPort, using: NWParameters(tls: tls))
    handshake.attach(connection)
    connection.stateUpdateHandler = { state in
        if case .ready = state { handshake.finish(true) }
        if case .failed = state { handshake.finish(false) }
    }
    connection.start(queue: .global())
    return handshake.wait()
}

// MARK: - Generation, metadata, persistence and endpoint validation

@Test(.timeLimit(.minutes(2)))
func SelfSignedEnsureGeneratesValidPersistentIdentity() throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let host = "mactheater-test.local"
    let store = SelfSignedIdentityStore(directory: directory)

    // Normalization: trim, lowercase and strip the trailing dot before validation/storage.
    let identity = try store.ensure(host: " MacTheater-Test.Local. ")
    #expect(identity.isSelfSigned)
    #expect(identity.id.count == 64)
    #expect(identity.title == host)
    #expect(identity.certificateSHA256 == identity.id)

    let metadata = try #require(try store.metadata())
    #expect(metadata.host == host)
    #expect(metadata.certificateSHA256 == identity.id)
    #expect(metadata.createdAt <= Date().addingTimeInterval(5))
    #expect(metadata.notAfter > Date())
    #expect(metadata.notAfter.timeIntervalSince(metadata.createdAt) > 360 * 24 * 60 * 60)
    #expect(metadata.identityFile.hasPrefix("identity-"))
    #expect(metadata.identityFile.hasSuffix(".p12"))
    #expect(metadata.passwordFile.hasPrefix("password-"))
    #expect(metadata.passwordFile.hasSuffix(".txt"))

    let san = selfSignedSAN(of: identity.certificate)
    #expect(san.contains { $0.label == "DNS Name" && $0.value == host })
    #expect(!san.contains { $0.label == "IP Address" })

    // 0700 directory, 0600 generated files, and no leftover openssl inputs (PEM/PKCS#12/work dirs).
    #expect(try selfSignedPermissions(directory) == 0o700)
    for name in [metadata.identityFile, metadata.passwordFile, SelfSignedIdentityStore.metadataFileName] {
        #expect(try selfSignedPermissions(directory.appendingPathComponent(name)) == 0o600)
    }
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(!names.contains { name in
        name.hasSuffix(".pem") || name.hasSuffix(".keychain-db") || name.hasPrefix(".work-") || name.hasPrefix(".metadata-")
    })
    #expect(names.contains(metadata.identityFile) && names.contains(metadata.passwordFile))

    // A brand-new store object (simulating the next app launch) reopens the same app-private
    // PKCS#12 identity.
    let reopened = SelfSignedIdentityStore(directory: directory)
    let loaded = try #require(try reopened.load(host: host))
    #expect(loaded.id == identity.id)
    #expect(loaded.isSelfSigned)
    let stored = try #require(try reopened.existing())
    #expect(stored.host == host)
    #expect(stored.identity.id == identity.id)
    #expect(stored.metadata == metadata)

    // ensure() reuses (does not regenerate) a matching, fresh identity.
    let reused = try reopened.ensure(host: host)
    #expect(reused.id == identity.id)
    #expect(try reopened.metadata()?.identityFile == metadata.identityFile)
    // A host mismatch is rejected by the read-only load path.
    #expect(try reopened.load(host: "other.local") == nil)

    // Endpoint policy: correct host succeeds; wrong host still fails despite the leaf anchor.
    let origin = try RemoteOrigin(host: host, port: 48_808)
    _ = try SecureRemoteEndpoint(origin: origin, identity: loaded).parameters()
    let wrongOrigin = try RemoteOrigin(host: "wrong.example", port: 48_808)
    #expect(throws: CinemaRemoteError.self) {
        _ = try SecureRemoteEndpoint(origin: wrongOrigin, identity: loaded).parameters()
    }
}

@Test(.timeLimit(.minutes(2)))
func SelfSignedStoreRegeneratesForNewHostAndRenewsBeforeExpiry() throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = SelfSignedIdentityStore(directory: directory)

    let firstHost = "mactheater-a.local"
    let first = try store.ensure(host: firstHost)
    let firstMetadata = try #require(try store.metadata())

    // A different host must never reuse the old certificate: generate a new SAN identity and
    // remove the old PKCS#12 + password files.
    let secondHost = "mactheater-b.local"
    let second = try store.ensure(host: secondHost)
    #expect(second.id != first.id)
    let secondMetadata = try #require(try store.metadata())
    #expect(secondMetadata.host == secondHost)
    #expect(selfSignedSAN(of: second.certificate).contains { $0.label == "DNS Name" && $0.value == secondHost })
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(firstMetadata.identityFile).path))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(firstMetadata.passwordFile).path))
    #expect(try store.load(host: firstHost) == nil)
    #expect(try store.load(host: secondHost)?.id == second.id)

    // Switching back is also a host change and regenerates.
    let back = try store.ensure(host: firstHost)
    #expect(back.id != second.id)
    let currentMetadata = try #require(try store.metadata())
    #expect(currentMetadata.host == firstHost)

    // More than 30 days left: reuse.
    let beforeMargin = try store.ensure(host: firstHost,
                                        now: currentMetadata.notAfter.addingTimeInterval(-31 * 24 * 60 * 60))
    #expect(beforeMargin.id == back.id)
    #expect(try store.metadata()?.identityFile == currentMetadata.identityFile)

    // Fewer than 30 days left: renew with a new identity and clean the previous identity files.
    let insideMargin = currentMetadata.notAfter.addingTimeInterval(-29 * 24 * 60 * 60)
    let renewed = try store.ensure(host: firstHost, now: insideMargin)
    #expect(renewed.id != back.id)
    let renewedMetadata = try #require(try store.metadata())
    #expect(renewedMetadata.host == firstHost)
    // The renewal was generated in the same wall-clock second as the old certificate, so compare
    // identity file and injected createdAt instead of assuming notAfter moved forward.
    #expect(renewedMetadata.identityFile != currentMetadata.identityFile)
    #expect(renewedMetadata.certificateSHA256 == renewed.id)
    #expect(renewedMetadata.createdAt > currentMetadata.createdAt)
    #expect(renewedMetadata.notAfter >= currentMetadata.notAfter)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(currentMetadata.identityFile).path))
    #expect(try store.load(host: firstHost, now: insideMargin)?.id == renewed.id)
}

@Test(.timeLimit(.minutes(2)))
func SelfSignedStoreRejectsExpiredAndRecoversFromCorruptState() throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = SelfSignedIdentityStore(directory: directory)
    let host = "mactheater-recover.local"
    let initial = try store.ensure(host: host)
    let initialMetadata = try #require(try store.metadata())

    // Injected time after notAfter: both read-only paths refuse the expired identity.
    #expect(try store.load(now: initialMetadata.notAfter.addingTimeInterval(1)) == nil)
    #expect(try store.existing(now: initialMetadata.notAfter.addingTimeInterval(1)) == nil)

    // Expired metadata (directly constructed): load rejects, ensure regenerates.
    let expiredMetadata = SelfSignedCertificateMetadata(
        host: initialMetadata.host, certificateSHA256: initialMetadata.certificateSHA256,
        createdAt: initialMetadata.createdAt, notAfter: Date().addingTimeInterval(-3600),
        identityFile: initialMetadata.identityFile, passwordFile: initialMetadata.passwordFile)
    try writeSelfSignedMetadata(expiredMetadata, to: directory)
    #expect(try store.load() == nil)
    #expect(try store.existing() == nil)
    let afterExpiry = try store.ensure(host: host)
    #expect(afterExpiry.id != initial.id)
    let refreshedMetadata = try #require(try store.metadata())
    #expect(refreshedMetadata.notAfter > Date())

    // Corrupt metadata: readable error on load; ensure rebuilds a working identity.
    try Data("not json".utf8).write(
        to: directory.appendingPathComponent(SelfSignedIdentityStore.metadataFileName), options: .atomic)
    #expect(throws: SelfSignedIdentityError.self) { _ = try store.load() }
    #expect(throws: SelfSignedIdentityError.self) { _ = try store.metadata() }
    let afterMetadataCorruption = try store.ensure(host: host)
    #expect(afterMetadataCorruption.id != afterExpiry.id)
    #expect(try store.load(host: host)?.id == afterMetadataCorruption.id)

    // Corrupt password file: unlock fails readably; ensure rebuilds.
    let goodMetadata = try #require(try store.metadata())
    try Data("wrong-password".utf8).write(
        to: directory.appendingPathComponent(goodMetadata.passwordFile), options: .atomic)
    #expect(throws: SelfSignedIdentityError.self) { _ = try store.load() }
    let afterPasswordCorruption = try store.ensure(host: host)
    #expect(afterPasswordCorruption.id != afterMetadataCorruption.id)

    // Corrupt PKCS#12 file: unlock/import fails readably; ensure rebuilds and removes the bad
    // file. Work on a copy of the directory so the corrupt bytes differ from the good store.
    let afterPasswordMetadata = try #require(try store.metadata())
    let copyDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("self-signed-copy-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: copyDirectory) }
    try FileManager.default.copyItem(at: directory, to: copyDirectory)
    let copyStore = SelfSignedIdentityStore(directory: copyDirectory)
    let copiedMetadata = try #require(try copyStore.metadata())
    #expect(copiedMetadata.certificateSHA256 == afterPasswordMetadata.certificateSHA256)
    try Data("this is not a PKCS#12 archive".utf8).write(
        to: copyDirectory.appendingPathComponent(copiedMetadata.identityFile), options: .atomic)
    #expect(throws: SelfSignedIdentityError.self) { _ = try copyStore.load() }
    let afterPKCS12Corruption = try copyStore.ensure(host: host)
    #expect(afterPKCS12Corruption.id != afterPasswordCorruption.id)
    #expect(!FileManager.default.fileExists(atPath: copyDirectory.appendingPathComponent(copiedMetadata.identityFile).path))
    #expect(try copyStore.load(host: host)?.id == afterPKCS12Corruption.id)

    // Invalid hosts are rejected before any directory/file/openssl work.
    let badDirectory = directory.appendingPathComponent("bad-host-store", isDirectory: true)
    let badStore = SelfSignedIdentityStore(directory: badDirectory)
    for bad in ["", "   ", "http://host", "host:443", "bad host", "a..b", "host/path", "bad@name"] {
        #expect(throws: SelfSignedIdentityError.self) { _ = try badStore.ensure(host: bad) }
    }
    #expect(!FileManager.default.fileExists(atPath: badDirectory.path))

    // The suggested hostname, when present, is already normalized and accepted by RemoteOrigin.
    if let suggested = SelfSignedIdentityStore.suggestedHostname() {
        #expect(suggested == suggested.lowercased())
        #expect(!suggested.hasSuffix("."))
        _ = try RemoteOrigin(host: suggested, port: 48_808)
    }
}

@Test(.timeLimit(.minutes(1)))
func SelfSignedIPv4HostUsesIPAddressSubjectAltName() throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = SelfSignedIdentityStore(directory: directory)
    let identity = try store.ensure(host: "127.0.0.1")
    let san = selfSignedSAN(of: identity.certificate)
    #expect(san.contains { $0.label == "IP Address" && $0.value == "127.0.0.1" })
    #expect(!san.contains { $0.label == "DNS Name" })
    #expect(try store.metadata()?.host == "127.0.0.1")

    let origin = try RemoteOrigin(host: "127.0.0.1", port: 48_808)
    _ = try SecureRemoteEndpoint(origin: origin, identity: identity).parameters()
    let wrong = try RemoteOrigin(host: "127.0.0.2", port: 48_808)
    #expect(throws: CinemaRemoteError.self) {
        _ = try SecureRemoteEndpoint(origin: wrong, identity: identity).parameters()
    }
}

// MARK: - Loopback HTTPS listener and restart reload

@MainActor
@Test(.timeLimit(.minutes(2)))
func SelfSignedIdentityStartsLoopbackSecureServiceAndReloadsAfterRestart() async throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    let host = "mactheater-loopback.local"

    var started: CinemaRemoteService?
    var startedPort: UInt16 = 0
    for _ in 0..<10 {
        guard let port = selfSignedFreePort(),
              let candidate = try? CinemaRemoteService(store: store, port: port, requireTLS: true) else { continue }
        do {
            _ = try candidate.configureSelfSignedTLS(host: host)
            try await candidate.start()
            started = candidate
            startedPort = port
            break
        } catch {
            candidate.stop(persistEnabled: false)
        }
    }
    let service = try #require(started)
    defer { service.stop(persistEnabled: false) }
    #expect(service.isRunning && service.isSecure)
    #expect(service.requiresTLS)
    #expect(service.secureHost == host)
    #expect(await selfSignedHandshakeSucceeds(port: startedPort))

    // The app-private directory is derived next to the injected store, never the real user store.
    #expect(service.selfSignedIdentityDirectory.standardizedFileURL.path
        == directory.appendingPathComponent("tls-selfsigned", isDirectory: true).standardizedFileURL.path)
    #expect(FileManager.default.fileExists(atPath: service.selfSignedIdentityDirectory.path))

    let url = try #require(service.url)
    #expect(url.scheme == "https")
    #expect(url.host == host)
    #expect(url.port == Int(startedPort))
    #expect(url.path == "/pair")
    #expect(service.ensurePairingCode() != nil)
    #expect(service.pairingURL?.scheme == "https")
    #expect(service.pairingURL?.host == host)

    service.stop(persistEnabled: false)
    #expect(!service.isRunning)

    // "Next launch": a fresh service built from the same store loads the stored identity read-only
    // and binds HTTPS on a new loopback port without regenerating the certificate.
    var reloaded: CinemaRemoteService?
    for _ in 0..<10 {
        guard let port = selfSignedFreePort(),
              let candidate = try? CinemaRemoteService(store: store, port: port, requireTLS: true) else { continue }
        do {
            let loadedHost = try candidate.loadStoredSelfSignedTLS()
            guard loadedHost == host, candidate.isSecure, candidate.secureHost == host,
                  !candidate.isRunning else {
                candidate.stop(persistEnabled: false)
                continue
            }
            try await candidate.start()
            reloaded = candidate
            break
        } catch {
            candidate.stop(persistEnabled: false)
        }
    }
    let afterRestart = try #require(reloaded)
    defer { afterRestart.stop(persistEnabled: false) }
    #expect(afterRestart.isRunning && afterRestart.isSecure)
    #expect(afterRestart.secureHost == host)
    let restartedURL = try #require(afterRestart.url)
    #expect(restartedURL.scheme == "https")
    #expect(restartedURL.host == host)
    #expect(restartedURL.path == "/pair")
    let restartedPort = try #require(restartedURL.port)
    #expect(restartedPort != Int(startedPort))
    #expect(await selfSignedHandshakeSucceeds(port: UInt16(restartedPort)))
    #expect(afterRestart.ensurePairingCode() != nil)
    #expect(afterRestart.pairingURL?.scheme == "https")
}

@MainActor
@Test(.timeLimit(.minutes(2)))
func SelfSignedLegacySchemaIsReplacedByMemoryImportedIdentity() async throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    let host = "mactheater-legacy.local"
    guard let firstPort = selfSignedFreePort(),
          let first = try? CinemaRemoteService(store: store, port: firstPort, requireTLS: true) else {
        Issue.record("无法分配回环端口")
        return
    }
    _ = try first.configureSelfSignedTLS(host: host)
    let identityStore = SelfSignedIdentityStore(directory: first.selfSignedIdentityDirectory)
    let original = try #require(try identityStore.metadata())
    #expect(original.schemaVersion == SelfSignedCertificateMetadata.currentSchemaVersion)
    #expect(identityStore.legacyHost() == nil)
    first.stop(persistEnabled: false)

    // A 1.5.0.3–1.5.0.5 identity: same files, schema 1. Loading it must replace the legacy
    // identity instead of trying to open a file keychain (which would ask for a password).
    let metadataURL = first.selfSignedIdentityDirectory.appendingPathComponent(SelfSignedIdentityStore.metadataFileName)
    var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as? [String: Any])
    object["schemaVersion"] = 1
    try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: metadataURL)
    #expect(identityStore.legacyHost() == host)
    #expect(throws: SelfSignedIdentityError.self) { _ = try identityStore.existing() }

    guard let secondPort = selfSignedFreePort(),
          let second = try? CinemaRemoteService(store: store, port: secondPort, requireTLS: true) else {
        Issue.record("无法分配回环端口")
        return
    }
    defer { second.stop(persistEnabled: false) }
    let loaded = try second.loadStoredSelfSignedTLS()
    #expect(loaded == host)
    #expect(second.isSecure && second.secureHost == host)
    let replaced = try #require(try identityStore.metadata())
    #expect(replaced.schemaVersion == SelfSignedCertificateMetadata.currentSchemaVersion)
    #expect(replaced.certificateSHA256 != original.certificateSHA256)
    #expect(replaced.identityFile != original.identityFile)
    #expect(identityStore.legacyHost() == nil)
    #expect(!FileManager.default.fileExists(atPath: first.selfSignedIdentityDirectory.appendingPathComponent(original.identityFile).path))
    try await second.start()
    #expect(second.isRunning)
    #expect(await selfSignedHandshakeSucceeds(port: second.port))
}

// MARK: - Pairing card automatic self-signed setup

@MainActor
@Test(.timeLimit(.minutes(2)))
func pairingCardModelAutoConfiguresSelfSignedTLSForTLSRequiredService() async throws {
    let suggested = try #require(SelfSignedIdentityStore.suggestedHostname())
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))

    var activated: (model: RemotePairingCardModel, service: CinemaRemoteService)?
    for _ in 0..<10 {
        guard let port = selfSignedFreePort(),
              let service = try? CinemaRemoteService(store: store, port: port, requireTLS: true) else { continue }
        let model = RemotePairingCardModel(service: service)
        await model.activate()
        if model.isRunning {
            activated = (model, service)
            break
        }
        model.deactivate()
        service.stop(persistEnabled: false)
    }
    let pair = try #require(activated)
    let model = pair.model
    let service = pair.service
    defer {
        model.deactivate()
        model.stopService()
        service.stop(persistEnabled: false)
    }

    // Entering the page (activate → ensureStarted) reused/generated the self-signed identity
    // automatically; there was no manual certificate selection step.
    #expect(model.isActive && model.isRunning)
    #expect(service.isRunning && service.isSecure)
    #expect(service.secureHost == suggested)
    #expect(model.lastError == nil)
    #expect(model.pairingCode != nil)
    let pairingURL = try #require(model.pairingURL)
    #expect(pairingURL.scheme == "https")
    #expect(pairingURL.host == suggested)
    #expect(try SelfSignedIdentityStore(directory: service.selfSignedIdentityDirectory).metadata()?.host == suggested)
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func pairingCardModelKeepsReadableErrorWhenSelfSignedSetupFails() async throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    // Occupy the app-private certificate directory path with a plain file so setup must fail.
    try Data("blocked".utf8).write(to: directory.appendingPathComponent("tls-selfsigned"))
    let port = try #require(selfSignedFreePort())
    let service = try CinemaRemoteService(store: store, port: port, requireTLS: true)
    defer { service.stop(persistEnabled: false) }
    let model = RemotePairingCardModel(service: service)
    await model.activate()
    defer { model.deactivate() }

    #expect(!model.isRunning && !service.isRunning)
    #expect(!service.isSecure)
    let message = try #require(model.lastError)
    #expect(message.contains("无法保存自签名证书"))
    #expect(service.lastError == message)
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func SelfSignedPairingCardModelDoesNotAutoUpgradeLegacyNonTLSService() async throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    try store.update {
        $0.settings.tlsRequired = false
        $0.settings.tlsChoiceMade = true
    }

    var activated: (model: RemotePairingCardModel, service: CinemaRemoteService)?
    for _ in 0..<10 {
        guard let port = selfSignedFreePort(),
              let service = try? CinemaRemoteService(store: store, port: port) else { continue }
        let model = RemotePairingCardModel(service: service)
        await model.activate()
        if model.isRunning { activated = (model, service); break }
        model.deactivate()
        service.stop(persistEnabled: false)
    }
    let pair = try #require(activated)
    defer {
        pair.model.deactivate()
        pair.model.stopService()
        pair.service.stop(persistEnabled: false)
    }

    // requireTLS: false keeps the historical HTTP path: no certificate is generated, no TLS is
    // configured, and no app-private directory is created.
    #expect(pair.model.isRunning && pair.service.isRunning)
    #expect(!pair.service.isSecure)
    #expect(!pair.service.requiresTLS)
    #expect(pair.service.url?.scheme != "https")
    #expect(!FileManager.default.fileExists(atPath: pair.service.selfSignedIdentityDirectory.path))
}

@MainActor
@Test func remoteSettingsDecodeMissingTLSRequiredAsHTTPS() throws {
    let json = Data(#"{"enabled":true,"port":48808,"macMuted":false}"#.utf8)
    let settings = try JSONDecoder().decode(CinemaRemoteSettings.self, from: json)
    #expect(settings.enabled && settings.port == 48808 && settings.tlsRequired && !settings.tlsChoiceMade)
}

@MainActor
@Test func remoteSettingsIgnoreImplicitPlaintextButKeepExplicitChoice() throws {
    // 1.5.0.24/.25 wrote tlsRequired=false without a choice marker: restore HTTPS because
    // a browser only exposes the microphone in a secure context.
    let implicit = Data(#"{"enabled":true,"port":48808,"macMuted":false,"tlsRequired":false}"#.utf8)
    let migrated = try JSONDecoder().decode(CinemaRemoteSettings.self, from: implicit)
    #expect(migrated.tlsRequired && !migrated.tlsChoiceMade)
    // A deliberate opt-out from 1.5.0.26 onward carries the marker and must survive reload.
    let explicit = Data(#"{"enabled":true,"port":48808,"macMuted":false,"tlsRequired":false,"tlsChoiceMade":true}"#.utf8)
    let plaintext = try JSONDecoder().decode(CinemaRemoteSettings.self, from: explicit)
    #expect(!plaintext.tlsRequired && plaintext.tlsChoiceMade)
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func plaintextRemoteStartsWithoutCertificateWhenTLSUnchecked() async throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    try store.update {
        $0.settings.tlsRequired = false
        $0.settings.tlsChoiceMade = true
    }
    let port = try #require(selfSignedFreePort())
    let service = try CinemaRemoteService(store: store, port: port, requireTLS: false)
    defer { service.stop(persistEnabled: false) }
    try service.setRequiresTLS(false)
    try await service.start()
    #expect(service.isRunning && !service.isSecure && !service.requiresTLS)
    #expect(service.url?.scheme == "http")
    #expect(!FileManager.default.fileExists(atPath: service.selfSignedIdentityDirectory.path))
    #expect(service.phoneChannelReady)
    #expect(service.voiceAdmission(for: CinemaRemoteDevice(name: "测试手机", tokenSHA256: "hash")) == .unauthorized)
    service.stop(persistEnabled: false)
    try service.setRequiresTLS(true)
    #expect(service.requiresTLS)
    let reloaded = try CinemaRemoteStore(fileURL: store.fileURL)
    #expect(reloaded.value.settings.tlsRequired && reloaded.value.settings.tlsChoiceMade)
}

@MainActor
@Test func explicitPlaintextChoiceSurvivesStoreReload() throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    try store.update {
        $0.settings.tlsRequired = false
        $0.settings.tlsChoiceMade = true
    }
    let reloaded = try CinemaRemoteStore(fileURL: store.fileURL)
    #expect(!reloaded.value.settings.tlsRequired && reloaded.value.settings.tlsChoiceMade)
}

@MainActor
@Test func setRequiresTLSRecordsTheExplicitPlaintextChoice() throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    #expect(store.value.settings.tlsRequired && !store.value.settings.tlsChoiceMade)
    let service = try CinemaRemoteService(store: store, port: 48_808, requireTLS: true)
    defer { service.stop(persistEnabled: false) }
    try service.setRequiresTLS(false)
    #expect(!service.requiresTLS)
    let reloaded = try CinemaRemoteStore(fileURL: store.fileURL)
    #expect(!reloaded.value.settings.tlsRequired && reloaded.value.settings.tlsChoiceMade)
}

@MainActor
@Test func legacyStoreWithoutTLSChoiceMigratesToHTTPS() throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("store.json")
    // 1.5.0.25 wrote this exact shape for a plaintext store: no tlsChoiceMade marker.
    let old = Data(#"{"schemaVersion":1,"settings":{"enabled":true,"port":48808,"macMuted":false,"tlsRequired":false},"devices":[]}"#.utf8)
    try old.write(to: file)
    let store = try CinemaRemoteStore(fileURL: file)
    #expect(store.value.settings.tlsRequired)
    #expect(!store.value.settings.tlsChoiceMade)
}

// MARK: - No-Keychain policy

/// The user's standing requirement is "no Keychain ever". Runtime sources must not call any
/// Keychain API, and the old "choose an existing Keychain certificate" path must stay gone.
/// The app-private PKCS#12 imported into memory only (`kSecImportToMemoryOnly`) plus the
/// non-Keychain Security APIs (`SecRandomCopyBytes`, `SecCertificate`, `SecIdentity`,
/// `SecTrust`) remain in use.
@Test func selfSignedRuntimeSourcesContainNoKeychainAPIs() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let sources = root.appendingPathComponent("Sources", isDirectory: true)
    let files = try FileManager.default.subpathsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
    let forbidden = [#"Sec(?:Item|Keychain)"#, #"kSec(?:Use|Class|Attr)"#, #"RemoteIdentity\.available"#]
    var violations: [String] = []
    for file in files {
        let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
        for pattern in forbidden where text.range(of: pattern, options: .regularExpression) != nil {
            violations.append("\(file): \(pattern)")
        }
    }
    #expect(violations.isEmpty, "runtime sources must not use Keychain APIs: \(violations)")
    #expect(!FileManager.default.fileExists(atPath: sources.appendingPathComponent("CoreKit/Keychain.swift").path))

    let identitySource = try String(contentsOf: sources.appendingPathComponent("M14Ops/Remote/SelfSignedIdentity.swift"), encoding: .utf8)
    #expect(identitySource.contains("kSecImportToMemoryOnly"))
    #expect(identitySource.contains("SecRandomCopyBytes"))
    #expect(identitySource.contains("SecCertificate"))
    let setupSource = try String(contentsOf: sources.appendingPathComponent("MTApp/SecureRemoteSetup.swift"), encoding: .utf8)
    #expect(!setupSource.contains("DisclosureGroup"))
    #expect(!setupSource.contains("identities"))
}

private actor PlaintextVoiceRouteSpy: VoiceTranscribing {
    private(set) var calls = 0

    func transcribe(wavData: Data) async throws -> String {
        calls += 1
        return "不应被调用"
    }
}

/// The browser can never expose the microphone on a plaintext LAN origin. The voice route must
/// therefore refuse before touching the transcriber (and still give game mode its 409 priority).
@MainActor
@Test(.timeLimit(.minutes(1)))
func plaintextVoiceRouteRefusesBeforeTranscription() async throws {
    let directory = try selfSignedTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    try store.update {
        $0.settings.tlsRequired = false
        $0.settings.tlsChoiceMade = true
    }
    var started: CinemaRemoteService?
    for _ in 0..<10 {
        guard let port = selfSignedFreePort(),
              let candidate = try? CinemaRemoteService(store: store, port: port, requireTLS: false) else { continue }
        do { try await candidate.start(); started = candidate; break }
        catch { candidate.stop(persistEnabled: false) }
    }
    let service = try #require(started)
    defer { service.stop(persistEnabled: false) }
    let spy = PlaintextVoiceRouteSpy()
    service.voiceTranscriber = spy
    service.aiHub.handler = { _, emit in emit(.done, "ok") }
    #expect(service.phoneChannelReady)

    let base = try #require(URL(string: "http://127.0.0.1:\(service.port)"))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 20
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let nonce = try #require(service.ensurePairingCode())
    var pair = URLRequest(url: base.appendingPathComponent("api/pair/redeem"))
    pair.httpMethod = "POST"
    pair.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    pair.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
    pair.httpBody = try JSONSerialization.data(
        withJSONObject: ["nonce": nonce, "deviceName": "明文语音回归手机"])
    let (_, pairResponse) = try await session.data(for: pair)
    let pairHTTP = try #require(pairResponse as? HTTPURLResponse)
    #expect(pairHTTP.statusCode == 200)
    let headers = pairHTTP.allHeaderFields
    let setCookie = (headers["Set-Cookie"] as? String)
        ?? headers.first { ($0.key as? String)?.lowercased() == "set-cookie" }
            .flatMap { $0.value as? String }
    let cookie = try #require(setCookie?.split(separator: ";").first.map(String.init))

    func postVoice() async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: base.appendingPathComponent("api/ai/voice"))
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.httpBody = Data(repeating: 0, count: 64)
        let (data, response) = try await session.data(for: request)
        return (data, try #require(response as? HTTPURLResponse))
    }

    let (data, response) = try await postVoice()
    #expect(response.statusCode == 403)
    #expect(String(decoding: data, as: UTF8.self).contains("HTTPS"))
    #expect(await spy.calls == 0)

    service.setGameMode(true)
    let (_, gameData) = try await postVoice()
    #expect(gameData.statusCode == 409)
    #expect(await spy.calls == 0)
}
