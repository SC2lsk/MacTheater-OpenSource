// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import M13Shell
import M14Ops

// Tests for the 1.3.1 phone-remote cards: automatic pairing code generation / refresh in
// `CinemaRemoteService`, the shared `RemotePairingCardModel`, and the Settings → 手机遥控 page
// exposed by `T18ShellModel`. Every test uses a temporary store and a random high port; the real
// 47808 listener, the real `~/Library/Application Support/MacTheater/remote` store and real audio
// are never touched (Mac mute uses a stubbed handler).

// MARK: - Helpers

@MainActor
private func makeCardTestService() async throws -> (directory: URL, service: CinemaRemoteService) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-card-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    var lastError: (any Error)?
    for _ in 0..<6 {
        let service = try CinemaRemoteService(store: store, port: UInt16.random(in: 48_500...60_000))
        do {
            try await service.start()
            return (directory, service)
        } catch {
            lastError = error
        }
    }
    try? FileManager.default.removeItem(at: directory)
    throw lastError ?? CinemaRemoteError.listenFailed
}

private func nonce(in url: URL?) -> String? {
    guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    return components.queryItems?.first { $0.name == "nonce" }?.value
}

/// Minimal raw HTTP POST so the test exercises the real `/api/pair/redeem` endpoint without any
/// URLSession/ATS quirk. The blocking socket work runs on a detached task: the candidate service
/// delivers all Network callbacks on the main queue, so blocking the MainActor would deadlock.
private func rawRedeem(port: UInt16, nonce: String, name: String) async throws -> (status: Int, raw: Data) {
    try await Task.detached(priority: .userInitiated) {
        try blockingRedeem(port: port, nonce: nonce, name: name)
    }.value
}

private func blockingRedeem(port: UInt16, nonce: String, name: String) throws -> (status: Int, raw: Data) {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw CinemaRemoteError.listenFailed }
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { throw CinemaRemoteError.listenFailed }
    var readTimeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &readTimeout, socklen_t(MemoryLayout<timeval>.size))
    let body = try JSONSerialization.data(withJSONObject: ["nonce": nonce, "deviceName": name])
    let host = "127.0.0.1:\(port)"
    let head = "POST /api/pair/redeem HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    var request = Data(head.utf8)
    request.append(body)
    request.withUnsafeBytes { raw in
        var sent = 0
        while sent < raw.count {
            let n = send(descriptor, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
            if n <= 0 { break }
            sent += n
        }
    }
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = recv(descriptor, &buffer, buffer.count, 0)
        if n <= 0 { break }
        response.append(contentsOf: buffer[0..<n])
    }
    let text = String(decoding: response, as: UTF8.self)
    let firstLine = text.components(separatedBy: "\r\n").first ?? ""
    let status = Int(firstLine.split(separator: " ").dropFirst().first ?? "") ?? -1
    return (status, response)
}

// MARK: - Pairing nonce lifetime policy

@MainActor @Test func pairingNonceLifetimeIsCentralizedAtTenMinutes() throws {
    #expect(CinemaRemoteService.pairingNonceLifetimeSeconds == 600)
    #expect(CinemaRemoteService.pairingNonceLifetime == 600)
    #expect(CinemaRemoteService.pairingNonceLifetimeLabel == "10 分钟")

    let now = Date()
    #expect(CinemaRemoteService.pairingRemainingSeconds(until: now.addingTimeInterval(600), now: now) == 600)
    // The countdown is no longer capped at the old 60-second lifetime.
    #expect(CinemaRemoteService.pairingRemainingSeconds(until: now.addingTimeInterval(60), now: now) == 60)
    #expect(CinemaRemoteService.pairingRemainingSeconds(until: now.addingTimeInterval(900), now: now) == 600)
    #expect(CinemaRemoteService.pairingRemainingSeconds(until: now.addingTimeInterval(-1), now: now) == 0)
    #expect(CinemaRemoteService.pairingRemainingSeconds(until: nil, now: now) == 0)
}

// MARK: - CinemaRemoteService pairing additions

@MainActor @Test(.timeLimit(.minutes(1))) func remotePairingCodeAutoGeneratesRefreshesAndBuildsURL() async throws {
    let (directory, service) = try await makeCardTestService()
    defer { service.stop(persistEnabled: false); try? FileManager.default.removeItem(at: directory) }
    // The test service must never be the real listener port.
    #expect(service.port != 47808)
    #expect(service.isRunning)

    // Stopped service: no code, no URL, no expiry, and ensurePairingCode never creates one.
    service.stop(persistEnabled: false)
    #expect(service.ensurePairingCode() == nil)
    #expect(service.pairingCode == nil)
    #expect(service.pairingURL == nil)
    #expect(service.pairingExpiresAt == nil)
    #expect(service.pairingRemainingSeconds == 0)

    // Restart: ensurePairingCode creates the first 10-minute code automatically.
    try await Task.sleep(for: .milliseconds(200))
    try await service.startIfNeeded()
    #expect(service.isRunning)
    let t0 = Date()
    let first = try #require(service.ensurePairingCode(now: t0))
    #expect(service.pairingCode == first)
    #expect(first.count >= 10)
    let expiry = try #require(service.pairingExpiresAt)
    #expect(abs(expiry.timeIntervalSince(t0.addingTimeInterval(CinemaRemoteService.pairingNonceLifetime))) < 0.5)
    #expect((1...CinemaRemoteService.pairingNonceLifetimeSeconds).contains(service.pairingRemainingSeconds))

    // pairingURL = service URL + one-time nonce query item.
    let url = try #require(service.pairingURL)
    #expect(url.path == "/pair" || url.path.hasSuffix("/pair"))
    #expect(url.port == Int(service.port))
    #expect(url.absoluteString.contains("nonce=\(first)"))
    #expect(nonce(in: url) == first)

    // An unexpired code is kept as-is, including past the old 60-second boundary; an expired one
    // is replaced automatically at the centralized 10-minute lifetime.
    #expect(service.ensurePairingCode(now: t0.addingTimeInterval(30)) == first)
    #expect(service.ensurePairingCode(now: t0.addingTimeInterval(60)) == first)
    #expect(service.ensurePairingCode(now: t0.addingTimeInterval(599.9)) == first)
    let second = try #require(service.ensurePairingCode(now: t0.addingTimeInterval(CinemaRemoteService.pairingNonceLifetime)))
    #expect(second != first)
    #expect(service.pairingCode == second)
    let expiry2 = try #require(service.pairingExpiresAt)
    #expect(abs(expiry2.timeIntervalSince(t0.addingTimeInterval(2 * CinemaRemoteService.pairingNonceLifetime))) < 0.5)
    #expect(service.pairingRemainingSeconds == CinemaRemoteService.pairingNonceLifetimeSeconds)
    #expect(nonce(in: service.pairingURL) == second)

    // Manual createPairingNonce keeps its 1.3.0 behaviour (always fresh, single use, same lifetime).
    let manual = service.createPairingNonce()
    #expect(service.pairingCode == manual)
    #expect(manual != second)
    #expect(nonce(in: service.pairingURL) == manual)

    // startIfNeeded on a running service is a no-op (same port, same code).
    try await service.startIfNeeded()
    #expect(service.isRunning)
    #expect(service.pairingCode == manual)
}

@MainActor @Test(.timeLimit(.minutes(1))) func remotePairingCodeAdvancesAfterPhonePairs() async throws {
    let (directory, service) = try await makeCardTestService()
    defer { service.stop(persistEnabled: false); try? FileManager.default.removeItem(at: directory) }

    let first = try #require(service.ensurePairingCode())
    let url = try #require(service.pairingURL)
    let urlNonce = try #require(nonce(in: url))
    #expect(urlNonce == first)

    // Redeeming through the real HTTP endpoint consumes the single-use nonce and clears the code.
    let redeemed = try await rawRedeem(port: service.port, nonce: urlNonce, name: "card-test-phone")
    #expect(redeemed.status == 200)
    #expect(service.devices.count == 1)
    #expect(service.devices.first?.name == "card-test-phone")
    #expect(service.pairingCode == nil)
    #expect(service.pairingURL == nil)

    // The next ensurePairingCode call hands out the next code; the consumed nonce stays invalid.
    let second = try #require(service.ensurePairingCode())
    #expect(second != first)
    #expect(service.pairingCode == second)
    #expect(nonce(in: service.pairingURL) == second)
    let replay = try await rawRedeem(port: service.port, nonce: first, name: "replay")
    #expect(replay.status == 400)
    let secondRedeem = try await rawRedeem(port: service.port, nonce: second, name: "card-test-phone-2")
    #expect(secondRedeem.status == 200)
    #expect(service.devices.count == 2)
    let third = try #require(service.ensurePairingCode())
    #expect(third != second)
}

@MainActor @Test(.timeLimit(.minutes(1))) func remotePairingNonceStaysRedeemablePastSixtySeconds() async throws {
    let (directory, service) = try await makeCardTestService()
    defer { service.stop(persistEnabled: false); try? FileManager.default.removeItem(at: directory) }

    // A QR code generated 90 seconds ago would have expired under the old 60-second lifetime.
    // With the 10-minute lifetime it must still redeem through the real HTTP endpoint.
    let createdAt = Date().addingTimeInterval(-90)
    let code = try #require(service.ensurePairingCode(now: createdAt))
    let expiry = try #require(service.pairingExpiresAt)
    #expect(abs(expiry.timeIntervalSince(createdAt.addingTimeInterval(CinemaRemoteService.pairingNonceLifetime))) < 0.5)
    #expect(expiry > Date(), "a nonce issued 90 s ago must still be inside the 10-minute lifetime")
    #expect(service.pairingRemainingSeconds > 60)

    let redeemed = try await rawRedeem(port: service.port, nonce: code, name: "slow-phone")
    #expect(redeemed.status == 200)
    #expect(service.devices.map(\.name) == ["slow-phone"])
    #expect(service.pairingCode == nil, "successful pairing still consumes the one-time nonce")

    // Single use: the same code cannot be redeemed a second time, even inside its lifetime.
    let replay = try await rawRedeem(port: service.port, nonce: code, name: "replay-phone")
    #expect(replay.status == 400)
    #expect(service.devices.count == 1)
}

@MainActor @Test(.timeLimit(.minutes(1))) func remotePairingNonceIsRejectedAfterTenMinuteExpiry() async throws {
    let (directory, service) = try await makeCardTestService()
    defer { service.stop(persistEnabled: false); try? FileManager.default.removeItem(at: directory) }

    // Issued 605 s ago: past the 10-minute lifetime, so the endpoint must reject it.
    let createdAt = Date().addingTimeInterval(-(CinemaRemoteService.pairingNonceLifetime + 5))
    let expired = try #require(service.ensurePairingCode(now: createdAt))
    let expiry = try #require(service.pairingExpiresAt)
    #expect(expiry <= Date())
    #expect(service.pairingRemainingSeconds == 0)

    let rejected = try await rawRedeem(port: service.port, nonce: expired, name: "too-late-phone")
    #expect(rejected.status == 400)
    #expect(service.devices.isEmpty)

    // The expired code is replaced automatically with a fresh full-lifetime nonce; the old code
    // stays invalid.
    let fresh = try #require(service.ensurePairingCode())
    #expect(fresh != expired)
    #expect(service.pairingRemainingSeconds > CinemaRemoteService.pairingNonceLifetimeSeconds - 5)
    #expect(service.pairingRemainingSeconds <= CinemaRemoteService.pairingNonceLifetimeSeconds)
    let staleReplay = try await rawRedeem(port: service.port, nonce: expired, name: "stale-phone")
    #expect(staleReplay.status == 400)
    let accepted = try await rawRedeem(port: service.port, nonce: fresh, name: "fresh-phone")
    #expect(accepted.status == 200)
    #expect(service.devices.map(\.name) == ["fresh-phone"])
}

// MARK: - RemotePairingCardModel

@MainActor @Test(.timeLimit(.minutes(1))) func remotePairingCardModelActivatesTicksAndControlsService() async throws {
    let (directory, service) = try await makeCardTestService()
    defer { service.stop(persistEnabled: false); try? FileManager.default.removeItem(at: directory) }
    // A running service is not required for the model's initial state; stop it and start from off.
    service.stop(persistEnabled: false)
    try await Task.sleep(for: .milliseconds(200))
    service.macMuteHandler = { _ in true }
    let model = RemotePairingCardModel(service: service)

    #expect(!model.isRunning)
    #expect(!model.isActive)
    #expect(model.pairingCode == nil)
    #expect(model.pairingURL == nil)
    #expect(model.remainingSeconds == 0)
    #expect(model.deviceCount == 0)
    #expect(model.devices.isEmpty)

    // Appearing on a page auto-starts the service and generates the first code (no manual click).
    await model.activate()
    #expect(model.isActive)
    #expect(model.isRunning)
    #expect(service.isRunning)
    #expect(model.pairingCode != nil)
    #expect(model.pairingURL != nil)
    #expect((1...CinemaRemoteService.pairingNonceLifetimeSeconds).contains(model.remainingSeconds))
    let first = try #require(model.pairingCode)
    #expect(nonce(in: model.pairingURL) == first)
    let firstExpiry = try #require(service.pairingExpiresAt)

    // A normal tick before expiry keeps the same code.
    model.tick(now: Date())
    #expect(model.pairingCode == first)
    // The old 60-second boundary no longer rotates the code: 61 s after it was issued the same
    // code is still shown and most of the 10-minute lifetime remains.
    model.tick(now: firstExpiry.addingTimeInterval(61 - CinemaRemoteService.pairingNonceLifetime))
    #expect(model.pairingCode == first, "a 61-second-old nonce must still be valid")
    #expect(model.remainingSeconds > 60)
    // A 0.5 s poll just before expiry keeps the current code and shows the last second...
    model.tick(now: firstExpiry.addingTimeInterval(-0.5))
    #expect(model.pairingCode == first, "a poll before expiry must not rotate the code early")
    #expect(model.remainingSeconds == 1)
    // ...and the first poll after expiry rotates it, resetting the countdown to 10 minutes.
    let expired = firstExpiry.addingTimeInterval(0.5)
    model.tick(now: expired)
    let second = try #require(model.pairingCode)
    #expect(second != first)
    #expect(model.remainingSeconds == CinemaRemoteService.pairingNonceLifetimeSeconds)
    #expect(nonce(in: model.pairingURL) == second)

    // Manual refresh always produces a fresh code while running.
    let third = try #require(model.refreshCode())
    #expect(third != second)
    #expect(model.pairingCode == third)
    #expect(model.remainingSeconds == CinemaRemoteService.pairingNonceLifetimeSeconds)

    // Pairing consumption: the next tick automatically shows the following code and device count.
    let redeemNonce = try #require(nonce(in: model.pairingURL))
    let redeemed = try await rawRedeem(port: service.port, nonce: redeemNonce, name: "model-phone")
    #expect(redeemed.status == 200)
    model.tick(now: Date())
    #expect(model.deviceCount == 1)
    #expect(model.devices.map(\.name) == ["model-phone"])
    let fourth = try #require(model.pairingCode)
    #expect(fourth != third)
    #expect(nonce(in: model.pairingURL) == fourth)

    // Mac mute goes through the service's confirmed handler contract and is mirrored on the model.
    #expect(await model.setMacMuted(true))
    #expect(model.macMuted)
    #expect(await model.setMacMuted(false))
    #expect(!model.macMuted)

    // Removing a device updates the published device list/count.
    let deviceID = try #require(model.devices.first?.id)
    #expect(model.removeDevice(deviceID))
    #expect(model.deviceCount == 0)
    #expect(model.devices.isEmpty)

    // Stop clears the code; toggle starts again and auto-generates a new code.
    model.stopService()
    #expect(!model.isRunning)
    #expect(!service.isRunning)
    #expect(model.pairingCode == nil)
    #expect(model.pairingURL == nil)
    #expect(model.remainingSeconds == 0)
    try await Task.sleep(for: .milliseconds(200))
    await model.toggleService()
    #expect(model.isRunning)
    #expect(model.pairingCode != nil)
    #expect(model.pairingURL != nil)
    await model.toggleService()
    #expect(!model.isRunning)
    #expect(model.pairingCode == nil)

    model.deactivate()
    #expect(!model.isActive)
}

@MainActor @Test(.timeLimit(.minutes(1))) func remotePairingCardModelReferenceCountsActivation() async throws {
    let (directory, service) = try await makeCardTestService()
    defer { service.stop(persistEnabled: false); try? FileManager.default.removeItem(at: directory) }
    let model = RemotePairingCardModel(service: service)

    // Two visible cards share one model: both activate, one leaving keeps polling alive.
    await model.activate()
    await model.activate()
    #expect(model.isActive)
    #expect(model.isRunning)
    let first = try #require(model.pairingCode)
    model.deactivate()
    #expect(model.isActive)
    let future = (service.pairingExpiresAt ?? Date()).addingTimeInterval(1)
    model.tick(now: future)
    let second = try #require(model.pairingCode)
    #expect(second != first, "polling must continue while another card is still active")

    // Last card leaves: polling stops, but the service keeps running for connected phones.
    model.deactivate()
    #expect(!model.isActive)
    #expect(service.isRunning, "leaving a card must not disconnect already-paired phones")
    let expired2 = (service.pairingExpiresAt ?? Date()).addingTimeInterval(120)
    model.tick(now: expired2)
    #expect(model.pairingCode == second, "inactive model must not auto-refresh codes on tick")
    #expect(model.remainingSeconds == 0)

    // Consume the code while no card is active: without polling it is not replaced...
    let consumeNonce = try #require(nonce(in: model.pairingURL))
    let consumed = try await rawRedeem(port: service.port, nonce: consumeNonce, name: "inactive-phone")
    #expect(consumed.status == 200)
    model.tick(now: Date())
    #expect(model.pairingCode == nil, "inactive model must not generate a new code on tick")

    // ...until a card is shown again: activate refreshes the consumed code automatically.
    await model.activate()
    #expect(model.isActive)
    let third = try #require(model.pairingCode)
    #expect(third != second)
    #expect(model.deviceCount == 1)
    #expect(model.remainingSeconds == CinemaRemoteService.pairingNonceLifetimeSeconds)
    model.deactivate()
    #expect(!model.isActive)

    // Retry/start and stop do not leak activation counts.
    await model.startService()
    #expect(model.isRunning)
    #expect(model.pairingCode != nil)
    model.stopService()
    #expect(!model.isRunning)
    model.deactivate() // extra deactivate clamps at zero; nothing underflows
    #expect(!model.isActive)
    model.deactivate()
    #expect(!model.isActive)
}

// MARK: - Settings page (T18ShellModel / T18Panel data)

@MainActor @Test func t18RemoteSettingsPageExposesCardAndServiceRows() async throws {
    let model = T18ShellModel(defaults: nil)
    model.openSettings()
    #expect(model.page == .settings)
    #expect(model.section == nil)

    /// Navigates the settings list to Section 手机遥控 the same way the panel/controller does.
    func enterRemoteSection() throws {
        let index = try #require(model.choices.firstIndex { $0.title == "手机遥控" })
        for _ in 0..<index { _ = model.handle(.move(.down)) }
        _ = model.handle(.confirm)
    }

    try enterRemoteSection()
    #expect(model.section == .remote)

    // Rows: start / stop / refresh QR / open management / connection help (+ back).
    let ids = model.choices.map(\.id)
    #expect(ids == ["remote-start", "remote-stop", "remote-refresh", "remote-management", "remote-help", "back"])
    let titles = model.choices.map(\.title)
    #expect(titles.contains("开启手机遥控服务"))
    #expect(titles.contains("停止手机遥控服务"))
    #expect(titles.contains("刷新配对二维码"))
    #expect(titles.contains("打开连接手机页面"))
    #expect(titles.contains("查看连接说明"))

    // Summary documents full-screen projection + the translucent dot + tap semantics.
    let summary = model.summary
    for token in ["画面", "遥控器", "Xbox", "触摸板", "文字输入", "双指", "摇杆", "滚动", "滑动", "图片", "全屏", "小白点", "点按", "光标", "A"] {
        #expect(summary.contains(token), "summary should mention \(token): \(summary)")
    }

    // Host-injected card view is exposed to T18Panel.
    #expect(model.remoteCardView == nil)
    model.remoteCardView = AnyView(Text("remote-card"))
    #expect(model.remoteCardView != nil)

    // Without host wiring, service rows explain that the service is not connected yet.
    model.choices.first { $0.id == "remote-start" }?.action()
    try await Task.sleep(for: .milliseconds(80))
    #expect(model.notice?.contains("尚未装配") == true)

    // Host wiring: async closures run and their notice text is published.
    var calls: [String] = []
    model.remoteStartService = { calls.append("start"); return "手机遥控服务已开启。" }
    model.remoteStopService = { calls.append("stop"); return "手机遥控服务已停止。" }
    model.remoteRefreshPairing = { calls.append("refresh"); return "已刷新配对二维码。" }
    model.choices.first { $0.id == "remote-start" }?.action()
    try await Task.sleep(for: .milliseconds(80))
    #expect(model.notice == "手机遥控服务已开启。")
    model.choices.first { $0.id == "remote-stop" }?.action()
    try await Task.sleep(for: .milliseconds(80))
    #expect(model.notice == "手机遥控服务已停止。")
    model.choices.first { $0.id == "remote-refresh" }?.action()
    try await Task.sleep(for: .milliseconds(80))
    #expect(model.notice == "已刷新配对二维码。")
    #expect(calls == ["start", "stop", "refresh"])

    // Connection help explains the new projection/dot/tap behaviour.
    model.choices.first { $0.id == "remote-help" }?.action()
    let help = try #require(model.notice)
    for token in ["画面", "遥控器", "Xbox", "触摸板", "文字输入", "双指", "摇杆", "滚动", "滑动", "图片", "全屏", "小白点", "点按", "光标", "A", "10 分钟"] {
        #expect(help.contains(token), "help should mention \(token): \(help)")
    }
    #expect(!help.contains("60 秒"), "help must not mention the old 60-second pairing lifetime")

    // English help follows the same 10-minute lifetime copy.
    model.setLanguage("en")
    model.choices.first { $0.id == "remote-help" }?.action()
    let englishHelp = try #require(model.notice)
    #expect(englishHelp.contains("10 minutes"), "English help should mention 10 minutes: \(englishHelp)")
    #expect(!englishHelp.contains("60 seconds"), "English help must not mention the old 60-second lifetime")
    model.setLanguage("zh")

    // Back returns to the section list; re-entering then opening management still works.
    _ = model.handle(.back)
    #expect(model.section == nil)
    #expect(model.page == .settings)
    try enterRemoteSection()
    #expect(model.section == .remote)
    var opened = false
    model.openRemoteManagement = { opened = true }
    model.choices.first { $0.id == "remote-management" }?.action()
    #expect(opened)
    #expect(model.page == .none)
}
