// SPDX-License-Identifier: GPL-3.0-or-later
// 1.3.7 快照限流：`/api/snapshot` 上限由 120 次/分钟提高到 480 次/分钟（滑动/点击后尽快刷新画面）。
import Foundation
import M14Ops
import Testing

@MainActor
private func startSnapshotTestService(store: CinemaRemoteStore) async throws -> CinemaRemoteService {
    var lastError: (any Error)?
    for _ in 0..<6 {
        let service = try CinemaRemoteService(store: store, port: UInt16.random(in: 48_500...60_000))
        do { try await service.start(); return service }
        catch { lastError = error }
    }
    throw lastError ?? CinemaRemoteError.listenFailed
}

/// 通过真实 `/api/pair/redeem` 配对一台测试手机，返回 `Cookie` 头。
@MainActor
private func pairSnapshotTestPhone(service: CinemaRemoteService, base: URL, session: URLSession) async throws -> String {
    let nonce = try #require(service.ensurePairingCode())
    var request = URLRequest(url: base.appendingPathComponent("api/pair/redeem"))
    request.httpMethod = "POST"
    request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
    request.httpBody = try JSONSerialization.data(withJSONObject: ["nonce": nonce, "deviceName": "快照限流测试手机"])
    request.timeoutInterval = 10
    let (_, response) = try await session.data(for: request)
    let http = try #require(response as? HTTPURLResponse)
    #expect(http.statusCode == 200)
    let headers = http.allHeaderFields
    let setCookie = (headers["Set-Cookie"] as? String)
        ?? headers.first { ($0.key as? String)?.lowercased() == "set-cookie" }.flatMap { $0.value as? String }
    let cookie = try #require(setCookie?.split(separator: ";").first.map(String.init))
    #expect(cookie.hasPrefix("mt_remote="))
    return cookie
}

/// 1.3.7：同一设备连续 480 次快照全部成功，第 481 次被限流（429）——
/// 上限确实从 120 提到 480（若仍是 120，第 121 次就会 429），且限流仍生效。
@MainActor @Test(.timeLimit(.minutes(2))) func remoteSnapshotLimitIs480PerMinute() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-snapshot-rate-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    let service = try await startSnapshotTestService(store: store)
    defer { service.stop(persistEnabled: false) }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let base = URL(string: "http://127.0.0.1:\(service.port)")!
    let jpeg = Data([0xff, 0xd8, 0xff, 0xe0, 0x42])
    service.snapshotHandler = { jpeg }
    let cookie = try await pairSnapshotTestPhone(service: service, base: base, session: session)

    var statuses: [Int] = []
    statuses.reserveCapacity(481)
    for _ in 0..<481 {
        var request = URLRequest(url: base.appendingPathComponent("api/snapshot"))
        request.httpMethod = "GET"
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.timeoutInterval = 10
        let (_, response) = try await session.data(for: request)
        statuses.append((response as? HTTPURLResponse)?.statusCode ?? -1)
    }
    #expect(statuses.prefix(480).allSatisfy { $0 == 200 })
    #expect(statuses.last == 429)
}
