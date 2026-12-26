// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import Testing
@testable import M14Ops

// P0 security regression for the revocation chain of CinemaRemoteService. A removed / re-bound
// device must not keep a live AI record, approval token or socket state; a stop/start cycle must
// not resurrect a previous request; changing the TLS authority must revoke every device that was
// bound to the old authority, not just delete it from the store.

private func aiRevokePhone(_ name: String, authority: String) -> CinemaRemoteDevice {
    var phone = CinemaRemoteDevice(name: name, tokenSHA256: "fixture-\(name)")
    phone.secureAuthority = authority
    phone.aiAllowed = true
    phone.approvalAllowed = true
    return phone
}

@MainActor
private func aiRevokeStore(_ devices: [CinemaRemoteDevice]) throws -> (directory: URL, store: CinemaRemoteStore) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ai-revoke-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    try store.update { $0.devices = devices }
    return (directory, store)
}

private func aiRevokeSend(_ id: UUID) -> Data {
    Data("{\"op\":\"send\",\"request\":\"\(id.uuidString)\",\"text\":\"进度\",\"consent\":true}".utf8)
}

private func aiRevokeResume(_ id: UUID, _ after: Int = 0) -> Data {
    Data("{\"op\":\"resume\",\"request\":\"\(id.uuidString)\",\"after\":\(after)}".utf8)
}

/// Ask the kernel for a currently unused loopback port instead of guessing into the ephemeral
/// range. Concurrent test suites (and normal outbound sockets) otherwise occasionally take a
/// random probe port and make an unrelated listener test flaky.
private func aiRevokeFreePort() -> UInt16? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else { return nil }
    var assigned = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &assigned) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    guard named == 0 else { return nil }
    return UInt16(bigEndian: assigned.sin_port)
}

@MainActor
private func aiRevokeStartService(store: CinemaRemoteStore) async -> CinemaRemoteService? {
    for _ in 0..<20 {
        guard let port = aiRevokeFreePort(),
              let candidate = try? CinemaRemoteService(store: store, port: port) else { continue }
        do { try await candidate.start(); return candidate } catch { }
    }
    return nil
}

@MainActor @Test func removingDeviceRevokesItsAIEventsAndApprovalRoom() throws {
    let phone = aiRevokePhone("phone", authority: "test.local:48808")
    let (directory, store) = try aiRevokeStore([phone])
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = try CinemaRemoteService(store: store, port: 48_808)
    var revoked: [UUID] = []
    service.onAccessRevoked = { revoked.append($0) }
    var handled = 0
    var emittedApproval: UUID?
    service.aiHub.deliver = { _, event in if event.kind == .approval { emittedApproval = event.approval } }
    service.aiHub.handler = { request, emit in
        if request.op == .send { handled += 1; emit(.approval, "https://example.invalid/x") }
        if request.op == .decide { handled += 1; emit(.done, "decided") }
    }
    let id = UUID()
    try service.aiHub.receive(aiRevokeSend(id), from: phone)
    #expect(handled == 1)
    #expect(service.aiHub.recordCount == 1)
    let approval = try #require(emittedApproval)

    #expect(service.removeDevice(phone.id))
    #expect(revoked == [phone.id], "the onAccessRevoked hook must cancel the turn and revoke pending approvals")
    #expect(service.devices.isEmpty && store.value.devices.isEmpty)
    #expect(service.aiHub.recordCount == 0 && service.aiHub.tombstoneCount == 0)
    // Old record, approval token and events are gone: neither resume nor a late approval works.
    #expect(throws: CinemaRemoteError.self) { try service.aiHub.receive(aiRevokeResume(id), from: phone) }
    let decide = Data("{\"op\":\"decide\",\"request\":\"\(id.uuidString)\",\"approval\":\"\(approval.uuidString)\",\"allow\":true}".utf8)
    #expect(throws: CinemaRemoteError.self) { try service.aiHub.receive(decide, from: phone) }
    #expect(handled == 1)
}

@MainActor @Test func secureAuthorityChangeRevokesEveryRemovedPairing() throws {
    let old = aiRevokePhone("old", authority: "old.local:48808")
    let kept = aiRevokePhone("kept", authority: "new.local:48808")
    let legacy = CinemaRemoteDevice(name: "legacy", tokenSHA256: "legacy") // no secureAuthority at all
    let (directory, store) = try aiRevokeStore([old, kept, legacy])
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = try CinemaRemoteService(store: store, port: 48_808)
    var revoked: [UUID] = []
    service.onAccessRevoked = { revoked.append($0) }
    service.aiHub.handler = { request, emit in if request.op == .send { emit(.done, "ok") } }
    let oldID = UUID(), keptID = UUID()
    try service.aiHub.receive(aiRevokeSend(oldID), from: old)
    try service.aiHub.receive(aiRevokeSend(keptID), from: kept)
    #expect(service.aiHub.recordCount == 2)

    // This is the store/hub half of configureTLS(host:identity:); the certificate endpoint is
    // validated first in configureTLS and cannot be fabricated without a real identity.
    try service.applySecureAuthority("new.local:48808")
    #expect(service.devices.map(\.id) == [kept.id])
    #expect(store.value.devices.map(\.id) == [kept.id])
    #expect(Set(revoked) == Set([old.id, legacy.id]))
    #expect(!revoked.contains(kept.id))
    #expect(service.aiHub.recordCount == 1 && service.aiHub.tombstoneCount == 0)
    // The removed devices' records are gone; the surviving device's log is intact.
    #expect(throws: CinemaRemoteError.self) { try service.aiHub.receive(aiRevokeResume(oldID), from: old) }
    try service.aiHub.receive(aiRevokeResume(keptID), from: kept)
}

@MainActor @Test(.timeLimit(.minutes(1))) func stopRevokesAIAndRestartCannotResumeOldRequest() async throws {
    let phone = aiRevokePhone("phone", authority: "test.local:48808")
    let (directory, store) = try aiRevokeStore([phone])
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = try #require(await aiRevokeStartService(store: store))
    defer { service.stop(persistEnabled: false) }
    var revoked: [UUID] = []
    service.onAccessRevoked = { revoked.append($0) }
    var handled = 0
    service.aiHub.handler = { request, emit in if request.op == .send { handled += 1; emit(.done, "ok") } }
    let id = UUID()
    try service.aiHub.receive(aiRevokeSend(id), from: phone)
    #expect(handled == 1 && service.aiHub.recordCount == 1 && service.isRunning)

    service.stop(persistEnabled: false)
    #expect(!service.isRunning)
    #expect(revoked == [phone.id])
    #expect(service.aiHub.recordCount == 0 && service.aiHub.tombstoneCount == 0)
    #expect(throws: CinemaRemoteError.self) { try service.aiHub.receive(aiRevokeResume(id), from: phone) }

    // A restart keeps the pairing (cookie stays valid) but never the previous turn's events.
    // Use a fresh service instance: rebinding the exact same port right after stop is flaky on
    // macOS and is not what the security property depends on.
    let afterRestart = try #require(await aiRevokeStartService(store: store))
    defer { afterRestart.stop(persistEnabled: false) }
    #expect(afterRestart.isRunning)
    afterRestart.aiHub.handler = { request, emit in if request.op == .send { handled += 1; emit(.done, "ok") } }
    #expect(afterRestart.devices.map(\.id) == [phone.id])
    #expect(throws: CinemaRemoteError.self) { try afterRestart.aiHub.receive(aiRevokeResume(id), from: phone) }
    #expect(handled == 1)
}
