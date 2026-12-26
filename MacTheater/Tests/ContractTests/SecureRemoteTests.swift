// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M14Ops

@Test func secureOriginMatchesExactAuthority() throws {
    let origin = try RemoteOrigin(host: "Cinema.Home.Example", port: 48808)
    #expect(origin.pairURL.absoluteString == "https://cinema.home.example:48808/pair")
    #expect(origin.accepts(host: "cinema.home.example:48808", origin: "https://cinema.home.example:48808"))
    for value in ["http://cinema.home.example:48808", "https://cinema.home.example", "https://wrong.example:48808", "https://cinema.home.example:48808/path", "null"] {
        #expect(!origin.accepts(host: "cinema.home.example:48808", origin: value))
    }
    #expect(!origin.accepts(host: "wrong.example:48808", origin: "https://cinema.home.example:48808"))
    #expect(origin.cookie("fixture").contains("; Secure; HttpOnly; SameSite=Strict"))
    for host in ["localhost/", "bad@name", "", "a..b", "not a host", "test:443", "bad.example?x"] {
        #expect(throws: CinemaRemoteError.self) { try RemoteOrigin(host: host, port: 48808) }
    }
}

@MainActor @Test func secureOnlyServiceNeverDowngrades() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("remote-test-\(UUID())/store.json")
    let service = try CinemaRemoteService(store: CinemaRemoteStore(fileURL: file), port: 48808, requireTLS: true)
    await #expect(throws: CinemaRemoteError.self) { try await service.start() }
    #expect(!service.isRunning && service.url == nil && !service.isSecure)
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func legacyPairingNeverGrantsAI() throws {
    let existing = CinemaRemoteDevice(name: "old", tokenSHA256: "stub")
    let data = try JSONEncoder().encode(existing)
    let decoded = try JSONDecoder().decode(CinemaRemoteDevice.self, from: data)
    #expect(!decoded.allowsAI && !decoded.allowsApproval)
    var secure = decoded
    secure.secureAuthority = "cinema.example:48808"
    #expect(!secure.allowsAI && !secure.allowsApproval)
    secure.aiAllowed = true; secure.approvalAllowed = true
    #expect(secure.allowsAI && secure.allowsApproval)
    secure.enabled = false
    #expect(!secure.allowsAI && !secure.allowsApproval)
}

@MainActor @Test func securePairingAutomaticallyGetsAllPermissions() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-auto-permissions-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    var phone = CinemaRemoteDevice(name: "iPhone", tokenSHA256: "secure-fixture")
    phone.secureAuthority = "cinema.example:48808"
    // Simulates a device paired by an older build with no manual toggles set.
    phone.aiAllowed = nil
    phone.approvalAllowed = nil
    let legacy = CinemaRemoteDevice(name: "old-http", tokenSHA256: "legacy-fixture")
    try store.update { $0.devices = [phone, legacy] }

    let service = try CinemaRemoteService(store: store, port: 48_808)
    let upgraded = try #require(service.devices.first { $0.id == phone.id })
    #expect(upgraded.allowsAI && upgraded.allowsApproval)
    #expect(store.value.devices.first { $0.id == phone.id }?.allowsAI == true)
    #expect(store.value.devices.first { $0.id == phone.id }?.allowsApproval == true)
    // Legacy HTTP pairings still never gain AI or approval permission.
    #expect(service.devices.first { $0.id == legacy.id }?.allowsAI == false)
    #expect(service.devices.first { $0.id == legacy.id }?.allowsApproval == false)

    var notSecure = legacy
    notSecure.grantAllSecurePermissions()
    #expect(!notSecure.allowsAI && !notSecure.allowsApproval)
}
