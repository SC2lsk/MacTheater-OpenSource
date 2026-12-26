// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M14Ops

@Test func remoteAIPanelIsSeparateAndEscaped() {
    #expect(RemoteAIPage.remoteHTML(allowed: false) == CinemaRemotePage.html)
    #expect(RemoteAIPage.remoteHTML(allowed: true).contains("href=\"/ai\""))
    #expect(RemoteAIPage.html.contains("/api/ai/ws"))
    #expect(!RemoteAIPage.html.contains("innerHTML"))
    #expect(!RemoteAIPage.html.contains("/api/action"))
}

@MainActor @Test func remoteAIDecisionConsumedOnce() throws {
    let hub = RemoteAIHub()
    var phone = CinemaRemoteDevice(name: "one", tokenSHA256: "fixture")
    phone.secureAuthority = "test.local:48808"; phone.aiAllowed = true; phone.approvalAllowed = true
    let id = UUID()
    var approval: UUID?, decisions = 0
    hub.deliver = { _, event in if event.kind == .approval { approval = event.approval } }
    hub.handler = { req, emit in
        if req.op == .send { emit(.approval, "https://example.invalid") }
        if req.op == .decide { decisions += 1 }
    }
    try hub.receive(Data("{\"op\":\"send\",\"request\":\"\(id)\",\"text\":\"打开\",\"consent\":true}".utf8), from: phone)
    let token = try #require(approval)
    let body = Data("{\"op\":\"decide\",\"request\":\"\(id)\",\"approval\":\"\(token)\",\"allow\":true}".utf8)
    phone.approvalAllowed = false
    #expect(throws: CinemaRemoteError.self) { try hub.receive(body, from: phone) }
    phone.approvalAllowed = true
    try hub.receive(body, from: phone)
    #expect(throws: CinemaRemoteError.self) { try hub.receive(body, from: phone) }
    #expect(decisions == 1)
}

@MainActor @Test func remoteAIRequiresEnabledDeviceAndConsent() throws {
    var phone = CinemaRemoteDevice(name: "test", tokenSHA256: "fixture")
    let hub = RemoteAIHub()
    let id = UUID(), body = Data("{\"op\":\"send\",\"request\":\"\(id)\",\"text\":\"进度\",\"consent\":true}".utf8)
    var calls = 0
    hub.handler = { _, _ in calls += 1 }
    phone.enabled = false
    #expect(throws: CinemaRemoteError.self) { try hub.receive(body, from: phone) }
    phone.enabled = true
    // 1.5.0.24+: a plaintext LAN device has no secureAuthority. CinemaRemoteService has
    // already gated its channel; the hub accepts it unless AI was explicitly denied.
    var denied = phone
    denied.aiAllowed = false
    #expect(throws: CinemaRemoteError.self) { try hub.receive(body, from: denied) }
    var secure = phone
    secure.secureAuthority = "test.local:48808"
    #expect(throws: CinemaRemoteError.self) { try hub.receive(body, from: secure) }
    secure.aiAllowed = true
    try hub.receive(body, from: phone)
    try hub.receive(body, from: secure)
    try hub.receive(body, from: secure)
    #expect(calls == 1)
    for extra in ["\"text\":\"改动\",\"consent\":true", "\"text\":\"进度\"", "\"text\":\"进度\",\"device\":\"other\",\"consent\":true"] {
        let invalid = Data("{\"op\":\"send\",\"request\":\"\(id)\",\(extra)}".utf8)
        #expect(throws: CinemaRemoteError.self) { try hub.receive(invalid, from: secure) }
    }
    #expect(calls == 1)
}

@MainActor @Test func remoteAIResumesWithoutReexecutionAndRevokes() throws {
    let hub = RemoteAIHub()
    var phone = CinemaRemoteDevice(name: "one", tokenSHA256: "fixture")
    phone.secureAuthority = "test.local:48808"; phone.aiAllowed = true
    var other = CinemaRemoteDevice(name: "two", tokenSHA256: "fixture2")
    other.secureAuthority = phone.secureAuthority; other.aiAllowed = true
    let id = UUID()
    let body = Data("{\"op\":\"send\",\"request\":\"\(id)\",\"text\":\"暂停\",\"consent\":true}".utf8)
    var seen: [RemoteAIEvent] = []
    hub.deliver = { device, event in if device == phone.id { seen.append(event) } }
    hub.handler = { _, emit in emit(.delta, "收到"); emit(.done, "完成") }
    try hub.receive(body, from: phone)
    let resume = Data("{\"op\":\"resume\",\"request\":\"\(id)\",\"after\":1}".utf8)
    #expect(throws: CinemaRemoteError.self) { try hub.receive(resume, from: other) }
    seen.removeAll(); try hub.receive(resume, from: phone)
    #expect(seen.map(\.seq) == [2,3])
    hub.revoke(phone.id)
    #expect(throws: CinemaRemoteError.self) { try hub.receive(resume, from: phone) }
}

// MARK: - P0 security regression: bounded long sessions and reconnect boundaries

private func aiSecurityPhone(_ name: String, authority: String = "test.local:48808") -> CinemaRemoteDevice {
    var phone = CinemaRemoteDevice(name: name, tokenSHA256: "fixture-\(name)")
    phone.secureAuthority = authority
    phone.aiAllowed = true
    phone.approvalAllowed = true
    return phone
}

private func aiSecuritySend(_ id: UUID, _ text: String = "进度") -> Data {
    Data("{\"op\":\"send\",\"request\":\"\(id.uuidString)\",\"text\":\"\(text)\",\"consent\":true}".utf8)
}

private func aiSecurityResume(_ id: UUID, _ after: Int) -> Data {
    Data("{\"op\":\"resume\",\"request\":\"\(id.uuidString)\",\"after\":\(after)}".utf8)
}

/// 64 sends per device / 256 globally used to be a hard, permanent wall: only terminal records
/// existed after that, yet they were never evicted, so every later send got `rateLimited`
/// ("请求频繁或会话已满"). The bounded window must compact the oldest terminal record to a
/// digest tombstone, accept new turns again, and still refuse to re-execute an evicted request.
@MainActor @Test func remoteAIBoundsRecordsWithDigestTombstonesAndNeverReexecutes() throws {
    let hub = RemoteAIHub(recordLimit: 4, perDeviceRecordLimit: 2, tombstoneLimit: 3)
    let phone = aiSecurityPhone("one")
    var clock = ContinuousClock.now
    hub.rateClock = { clock }
    var handled: [UUID] = []
    var delivered: [RemoteAIEvent] = []
    hub.deliver = { _, event in delivered.append(event) }
    hub.handler = { request, emit in handled.append(request.request); emit(.done, "完成") }

    func tick() { clock = clock + .seconds(61) }
    let k1 = UUID(), k2 = UUID(), k3 = UUID(), k4 = UUID(), k5 = UUID(), k6 = UUID()
    for (id, text) in [(k1, "一"), (k2, "二")] {
        try hub.receive(aiSecuritySend(id, text), from: phone); tick()
    }
    #expect(hub.recordCount == 2 && hub.tombstoneCount == 0)
    try hub.receive(aiSecuritySend(k3, "三"), from: phone); tick()
    #expect(hub.recordCount == 2 && hub.tombstoneCount == 1)
    #expect(handled == [k1, k2, k3])

    // Same request bytes after compaction: never reaches the handler again.
    delivered.removeAll()
    try hub.receive(aiSecuritySend(k1, "一"), from: phone)
    #expect(handled == [k1, k2, k3])
    #expect(delivered.map(\.kind) == [.done] && delivered.first?.seq == 3)
    // Different bytes under the same request id: refused, not executed.
    #expect(throws: CinemaRemoteError.self) { try hub.receive(aiSecuritySend(k1, "改"), from: phone) }
    #expect(handled == [k1, k2, k3])
    // Resume at the last seen sequence gets one archived terminal event; older boundaries fail
    // explicitly because the event log is gone; future/negative boundaries stay invalid.
    delivered.removeAll()
    try hub.receive(aiSecurityResume(k1, 2), from: phone)
    #expect(handled == [k1, k2, k3] && delivered.map(\.seq) == [3])
    #expect(throws: RemoteAIHubError.resultExpired) { try hub.receive(aiSecurityResume(k1, 0), from: phone) }
    #expect(throws: CinemaRemoteError.self) { try hub.receive(aiSecurityResume(k1, 4), from: phone) }
    #expect(handled == [k1, k2, k3])

    // Fill the compacted window: k4 evicts k2, k5 evicts k3, then the tombstone budget is full.
    try hub.receive(aiSecuritySend(k4, "四"), from: phone); tick()
    try hub.receive(aiSecuritySend(k5, "五"), from: phone); tick()
    #expect(hub.recordCount == 2 && hub.tombstoneCount == 3)
    #expect(handled == [k1, k2, k3, k4, k5])
    #expect(throws: RemoteAIHubError.sessionFull) { try hub.receive(aiSecuritySend(k6, "六"), from: phone) }
    #expect(handled == [k1, k2, k3, k4, k5])
    #expect(hub.recordCount == 2 && hub.tombstoneCount == 3)
    // The explicit refusal did not destroy the retained receipt; replay still does not execute.
    delivered.removeAll()
    try hub.receive(aiSecuritySend(k5, "五"), from: phone)
    #expect(handled == [k1, k2, k3, k4, k5])
    #expect(delivered.map(\.seq) == [1, 2])
}

/// The sliding 60-second rate window still applies at its boundary: it is not a licence to
/// bypass the new bounded-capacity path or to treat the 13th send as a record eviction.
@MainActor @Test func remoteAIRateLimitWindowBoundaryIsExact() throws {
    let hub = RemoteAIHub(recordLimit: 100, perDeviceRecordLimit: 100, tombstoneLimit: 100)
    let phone = aiSecurityPhone("rate")
    var clock = ContinuousClock.now
    hub.rateClock = { clock }
    hub.handler = { _, emit in emit(.done, "ok") }
    for _ in 0..<12 { try hub.receive(aiSecuritySend(UUID()), from: phone) }
    #expect(hub.recordCount == 12)
    let blocked = aiSecuritySend(UUID())
    do { try hub.receive(blocked, from: phone); Issue.record("13th send must be rate limited") }
    catch CinemaRemoteError.rateLimited { }
    catch { Issue.record("unexpected error for rate limit: \(error)") }
    clock = clock + .seconds(59)
    do { try hub.receive(aiSecuritySend(UUID()), from: phone); Issue.record("59s is still inside the 60s window") }
    catch CinemaRemoteError.rateLimited { }
    catch { Issue.record("unexpected error inside the rate window: \(error)") }
    clock = clock + .seconds(1)
    try hub.receive(blocked, from: phone)
    #expect(hub.recordCount == 13)
}

/// The global record cap evicts the globally oldest terminal record even when the sender is a
/// different device. Only that one record is compacted; the other devices' event logs survive.
@MainActor @Test func remoteAIEvictsAcrossDevicesAtTheGlobalCap() throws {
    let hub = RemoteAIHub(recordLimit: 3, perDeviceRecordLimit: 3, tombstoneLimit: 10)
    let a = aiSecurityPhone("a"), b = aiSecurityPhone("b"), c = aiSecurityPhone("c")
    var clock = ContinuousClock.now
    hub.rateClock = { clock }
    var delivered: [RemoteAIEvent] = []
    hub.deliver = { _, event in delivered.append(event) }
    var handled: [UUID] = []
    hub.handler = { request, emit in handled.append(request.request); emit(.done, "ok") }
    func tick() { clock = clock + .seconds(61) }
    let a1 = UUID(), a2 = UUID(), b1 = UUID(), c1 = UUID()
    try hub.receive(aiSecuritySend(a1, "a1"), from: a); tick()
    try hub.receive(aiSecuritySend(a2, "a2"), from: a); tick()
    try hub.receive(aiSecuritySend(b1, "b1"), from: b); tick()
    #expect(hub.recordCount == 3 && hub.tombstoneCount == 0)
    try hub.receive(aiSecuritySend(c1, "c1"), from: c); tick()
    #expect(hub.recordCount == 3 && hub.tombstoneCount == 1)
    #expect(handled == [a1, a2, b1, c1])
    // a1 was the globally oldest terminal record; a2 keeps its event log.
    #expect(throws: RemoteAIHubError.resultExpired) { try hub.receive(aiSecurityResume(a1, 0), from: a) }
    delivered.removeAll()
    try hub.receive(aiSecurityResume(a2, 0), from: a)
    #expect(delivered.map(\.seq) == [1, 2])
    #expect(handled == [a1, a2, b1, c1])
}

/// Full reconnect matrix: after 0, inside, at the end, past the end and negative boundaries;
/// another device cannot resume; a terminal `send` replay is idempotent and a changed payload
/// is rejected; terminal records refuse cancel/decide.
@MainActor @Test func remoteAIResumeBoundariesAndTerminalReplayAreClosed() throws {
    let hub = RemoteAIHub(recordLimit: 16, perDeviceRecordLimit: 16, tombstoneLimit: 16)
    let phone = aiSecurityPhone("one")
    let other = aiSecurityPhone("two", authority: "test.local:48808")
    var delivered: [RemoteAIEvent] = []
    hub.deliver = { device, event in if device == phone.id { delivered.append(event) } }
    var handled = 0
    hub.handler = { request, emit in
        if request.op == .send { handled += 1; emit(.delta, "a"); emit(.delta, "b"); emit(.done, "ok") }
    }
    let id = UUID()
    try hub.receive(aiSecuritySend(id), from: phone)
    #expect(delivered.map(\.seq) == [1, 2, 3, 4])
    #expect(delivered.map(\.kind) == [.accepted, .delta, .delta, .done])

    delivered.removeAll(); try hub.receive(aiSecurityResume(id, 0), from: phone)
    #expect(delivered.map(\.seq) == [1, 2, 3, 4])
    delivered.removeAll(); try hub.receive(aiSecurityResume(id, 2), from: phone)
    #expect(delivered.map(\.seq) == [3, 4])
    delivered.removeAll(); try hub.receive(aiSecurityResume(id, 4), from: phone)
    #expect(delivered.isEmpty)
    #expect(throws: CinemaRemoteError.self) { try hub.receive(aiSecurityResume(id, 5), from: phone) }
    #expect(throws: CinemaRemoteError.self) { try hub.receive(aiSecurityResume(id, -1), from: phone) }
    #expect(throws: CinemaRemoteError.self) { try hub.receive(aiSecurityResume(id, 0), from: other) }

    // Terminal send replay: returns the stored events without a second handler call.
    delivered.removeAll(); try hub.receive(aiSecuritySend(id), from: phone)
    #expect(handled == 1)
    #expect(delivered.map(\.seq) == [1, 2, 3, 4])
    #expect(throws: CinemaRemoteError.self) { try hub.receive(aiSecuritySend(id, "changed"), from: phone) }
    #expect(throws: CinemaRemoteError.self) {
        try hub.receive(Data("{\"op\":\"cancel\",\"request\":\"\(id.uuidString)\"}".utf8), from: phone)
    }
    #expect(throws: CinemaRemoteError.self) {
        try hub.receive(Data("{\"op\":\"decide\",\"request\":\"\(id.uuidString)\",\"allow\":true}".utf8), from: other)
    }
    #expect(handled == 1)
}

/// Reconnect while a turn is still running must deliver only the suffix after `after`; a cancel
/// from the owning device ends it exactly once; a revoked device loses both the live record and
/// the tombstone window.
@MainActor @Test func remoteAILiveResumeCancelAndRevoke() throws {
    let hub = RemoteAIHub(recordLimit: 4, perDeviceRecordLimit: 2, tombstoneLimit: 4)
    let phone = aiSecurityPhone("one")
    let clock = ContinuousClock.now
    hub.rateClock = { clock }
    var delivered: [RemoteAIEvent] = []
    hub.deliver = { _, event in delivered.append(event) }
    var cancels = 0
    hub.handler = { request, emit in
        if request.op == .send { emit(.delta, "s") }
        if request.op == .cancel { cancels += 1; emit(.failed, "已取消") }
    }
    let id = UUID()
    try hub.receive(aiSecuritySend(id), from: phone)
    #expect(delivered.map(\.seq) == [1, 2])
    delivered.removeAll()
    try hub.receive(aiSecurityResume(id, 0), from: phone)
    #expect(delivered.map(\.seq) == [1, 2])
    delivered.removeAll()
    try hub.receive(aiSecurityResume(id, 1), from: phone)
    #expect(delivered.map(\.seq) == [2])
    #expect(throws: CinemaRemoteError.self) { try hub.receive(aiSecurityResume(id, 0), from: aiSecurityPhone("other", authority: "test.local:48808")) }

    try hub.receive(Data("{\"op\":\"cancel\",\"request\":\"\(id.uuidString)\"}".utf8), from: phone)
    #expect(cancels == 1)
    #expect(delivered.last?.kind == .failed)
    #expect(throws: CinemaRemoteError.self) {
        try hub.receive(Data("{\"op\":\"cancel\",\"request\":\"\(id.uuidString)\"}".utf8), from: phone)
    }
    hub.revoke(phone.id)
    #expect(hub.recordCount == 0 && hub.tombstoneCount == 0)
    #expect(throws: CinemaRemoteError.self) { try hub.receive(aiSecurityResume(id, 0), from: phone) }
}
