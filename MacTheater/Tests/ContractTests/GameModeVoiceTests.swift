// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import Testing
@testable import M14Ops

// 1.5.0.16 游戏模式关闭本地语音模型 / 保持后台网页服务低占用。
// 覆盖：gameMode 下 `POST /api/ai/voice` 快速 409 且 transcriber 不被调用；进入游戏模式取消正在
// 转写的 whisper-cli 进程；退出游戏模式后语音恢复；后台 HTTPS/配对/state 服务保持可用；
// 以及 LocalVoiceTranscriber.cancelCurrent 的空闲安全与在途取消行为。

// MARK: - Fixtures

private func gameVoiceWAV(sampleCount: Int = 8_000) -> Data {
    let payload = Data(repeating: 0, count: sampleCount * 2)
    func u16(_ value: Int) -> Data { Data([UInt8(value & 0xff), UInt8((value >> 8) & 0xff)]) }
    func u32(_ value: Int) -> Data {
        Data([UInt8(value & 0xff), UInt8((value >> 8) & 0xff),
              UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)])
    }
    var data = Data("RIFF".utf8)
    data += u32(36 + payload.count)
    data += Data("WAVEfmt ".utf8)
    data += u32(16) + u16(1) + u16(1) + u32(16_000)
    data += u32(32_000) + u16(2) + u16(16)
    data += Data("data".utf8) + u32(payload.count) + payload
    return data
}

private func gameVoiceTempDirectory(_ label: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

private func gameVoiceFreePort() -> UInt16? {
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

private func writeGameVoiceScript(_ url: URL, _ body: String) throws {
    try Data(("#!/bin/sh\n" + body).utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
}

/// Fake whisper-cli: honor `-of <prefix>` and emit a fixed transcript, without loading a model.
private let gameVoiceSuccessScript = """
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "-of" ]; then out="$2"; shift 2; else shift; fi
done
printf '%s\\n' '暂停' > "$out.txt"
exit 0
"""

private actor GameVoiceSpy: VoiceTranscribing {
    private(set) var calls = 0
    let reply: String

    init(reply: String = "暂停") { self.reply = reply }

    func transcribe(wavData: Data) async throws -> String {
        calls += 1
        return reply
    }

    func cancelCurrent() async {}
}

// MARK: - Admission helper

@Test func gameModeVoiceAdmissionIsPureAndRestores() {
    #expect(CinemaRemoteService.voiceAdmission(gameMode: true, secure: true, allowsAI: true,
                                                aiAvailable: true, hasTranscriber: true) == .gameMode)
    // 游戏模式优先于所有授权条件：即使其它条件不满足也给出明确的游戏模式拒绝。
    #expect(CinemaRemoteService.voiceAdmission(gameMode: true, secure: false, allowsAI: false,
                                                aiAvailable: false, hasTranscriber: false) == .gameMode)
    #expect(CinemaRemoteService.voiceAdmission(gameMode: false, secure: true, allowsAI: true,
                                                aiAvailable: true, hasTranscriber: true) == .allowed)
    #expect(CinemaRemoteService.voiceAdmission(gameMode: false, secure: false, allowsAI: true,
                                                aiAvailable: true, hasTranscriber: true) == .unauthorized)
    #expect(CinemaRemoteService.voiceAdmission(gameMode: false, secure: true, allowsAI: false,
                                                aiAvailable: true, hasTranscriber: true) == .unauthorized)
    #expect(CinemaRemoteService.voiceAdmission(gameMode: false, secure: true, allowsAI: true,
                                                aiAvailable: false, hasTranscriber: true) == .unauthorized)
    #expect(CinemaRemoteService.voiceAdmission(gameMode: false, secure: true, allowsAI: true,
                                                aiAvailable: true, hasTranscriber: false) == .unauthorized)
    #expect(CinemaRemoteService.gameModeVoiceDisabledMessage == "游戏模式中已关闭语音模型")
}

// MARK: - LocalVoiceTranscriber.cancelCurrent

@Test func localVoiceCancelCurrentIsIdleSafeAndNextTranscriptionWorks() async throws {
    let directory = try gameVoiceTempDirectory("voice-cancel-idle")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("whisper-ok")
    try writeGameVoiceScript(executable, gameVoiceSuccessScript)
    let model = directory.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin")
    try Data([0]).write(to: model)
    let transcriber = LocalVoiceTranscriber(configuration: LocalVoiceConfiguration(
        executableURL: executable, modelURL: model))

    await transcriber.cancelCurrent() // idle: no-op
    #expect(try await transcriber.transcribe(wavData: gameVoiceWAV()) == "暂停")
    await transcriber.cancelCurrent() // finished: still no-op
    #expect(try await transcriber.transcribe(wavData: gameVoiceWAV()) == "暂停")
}

@Test(.timeLimit(.minutes(1)))
func localVoiceCancelCurrentTerminatesInflightProcessAndReleasesBusy() async throws {
    let directory = try gameVoiceTempDirectory("voice-cancel-inflight")
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appendingPathComponent("whisper.pid")
    let executable = directory.appendingPathComponent("whisper-slow")
    try writeGameVoiceScript(executable, "echo $$ > \"\(marker.path)\"\nexec /bin/sleep 30\n")
    let model = directory.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin")
    try Data([0]).write(to: model)
    let transcriber = LocalVoiceTranscriber(configuration: LocalVoiceConfiguration(
        executableURL: executable, modelURL: model, timeoutSeconds: 30))

    let task = Task { try await transcriber.transcribe(wavData: gameVoiceWAV()) }
    var started = false
    for _ in 0..<200 {
        if FileManager.default.fileExists(atPath: marker.path) { started = true; break }
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(started, "fake whisper-cli should have started")
    guard started else { task.cancel(); return }
    let pidText = (try? String(contentsOf: marker, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let pid = pid_t(pidText) ?? -1

    let clock = ContinuousClock.now
    await transcriber.cancelCurrent()
    do {
        _ = try await task.value
        Issue.record("cancelled transcription must throw")
    } catch let error as LocalVoiceError {
        #expect(error == .cancelled)
    } catch {
        Issue.record("unexpected error: \(error)")
    }
    #expect(clock.duration(to: .now) < .seconds(5))
    var gone = false
    for _ in 0..<100 {
        if pid > 0, kill(pid, 0) != 0, errno == ESRCH { gone = true; break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(gone, "whisper-cli process must be terminated")

    // busy/cancel flags are released: the actor accepts the next transcription again.
    try writeGameVoiceScript(executable, gameVoiceSuccessScript)
    #expect(try await transcriber.transcribe(wavData: gameVoiceWAV()) == "暂停")
}

// MARK: - HTTPS test client (self-signed listener + real pairing)

private final class GameVoiceTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

@MainActor
private struct GameVoiceHTTPSClient {
    let service: CinemaRemoteService
    let session: URLSession
    let base: URL
    let cookie: String

    func post(_ path: String, body: Data, contentType: String) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.httpBody = body
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return (data, http)
    }

    func get(_ path: String) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return (data, http)
    }

    func stop() {
        service.stop(persistEnabled: false)
        session.invalidateAndCancel()
    }
}

/// Start a real self-signed HTTPS listener on a kernel-assigned loopback port and pair one phone
/// through the public `/api/pair/redeem` route, so the voice endpoint is exercised as the app
/// actually serves it (secure + AI-granted device + configured transcriber).
@MainActor
private func startGameVoiceHTTPSClient(directory: URL) async throws -> GameVoiceHTTPSClient {
    var lastError: (any Error)?
    for _ in 0..<12 {
        guard let port = gameVoiceFreePort() else { continue }
        let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
        let service = try CinemaRemoteService(store: store, port: port, requireTLS: true)
        _ = try service.configureSelfSignedTLS(host: "127.0.0.1")
        do { try await service.start() }
        catch {
            lastError = error
            service.stop(persistEnabled: false)
            continue
        }
        let base = URL(string: "https://127.0.0.1:\(service.port)")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration, delegate: GameVoiceTrustDelegate(),
                                 delegateQueue: nil)
        do {
            let nonce = try #require(service.ensurePairingCode())
            var request = URLRequest(url: base.appendingPathComponent("api/pair/redeem"))
            request.httpMethod = "POST"
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
            request.httpBody = try JSONSerialization.data(
                withJSONObject: ["nonce": nonce, "deviceName": "游戏语音回归手机"])
            request.timeoutInterval = 20
            let (_, response) = try await session.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200, "pair/redeem over self-signed HTTPS must succeed")
            let headers = http.allHeaderFields
            let setCookie = (headers["Set-Cookie"] as? String)
                ?? headers.first { ($0.key as? String)?.lowercased() == "set-cookie" }
                    .flatMap { $0.value as? String }
            let cookie = try #require(setCookie?.split(separator: ";").first.map(String.init))
            return GameVoiceHTTPSClient(service: service, session: session, base: base, cookie: cookie)
        } catch {
            session.invalidateAndCancel()
            service.stop(persistEnabled: false)
            throw error
        }
    }
    throw lastError ?? CinemaRemoteError.listenFailed
}

// MARK: - HTTP route: game-mode refusal, low-occupancy service, restore after exit

@MainActor
@Test(.timeLimit(.minutes(2)))
func gameModeRejectsVoiceHTTPWithoutCallingTranscriberAndRestoresAfterExit() async throws {
    let directory = try gameVoiceTempDirectory("game-voice-http")
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = try await startGameVoiceHTTPSClient(directory: directory)
    defer { client.stop() }
    let service = client.service
    let spy = GameVoiceSpy(reply: "暂停")
    service.voiceTranscriber = spy
    service.aiHub.handler = { _, emit in emit(.done, "ok") }
    service.requestGameReturn = { true }

    // 1) 正常模式：语音经 HTTPS 正式路由交给 transcriber。
    let (firstData, firstResponse) = try await client.post(
        "api/ai/voice", body: gameVoiceWAV(), contentType: "audio/wav")
    #expect(firstResponse.statusCode == 200)
    let first = try #require(JSONSerialization.jsonObject(with: firstData) as? [String: Any])
    #expect(first["text"] as? String == "暂停")
    #expect(await spy.calls == 1)

    // 2) 游戏模式：快速 409、transcriber 不被调用，后台服务与游戏态仍在。
    service.setGameMode(true)
    #expect(service.gameMode && service.isRunning)
    let clock = ContinuousClock.now
    let (blockedData, blockedResponse) = try await client.post(
        "api/ai/voice", body: gameVoiceWAV(), contentType: "audio/wav")
    #expect(blockedResponse.statusCode == 409)
    #expect(clock.duration(to: .now) < .seconds(5), "game-mode voice refusal should be immediate")
    let blocked = try #require(JSONSerialization.jsonObject(with: blockedData) as? [String: Any])
    let blockedError = try #require(blocked["error"] as? [String: Any])
    #expect(blockedError["message"] as? String == CinemaRemoteService.gameModeVoiceDisabledMessage)
    #expect(await spy.calls == 1, "game mode must not reach the transcriber")

    let (stateData, stateResponse) = try await client.get("api/state")
    #expect(stateResponse.statusCode == 200)
    let state = try #require(JSONSerialization.jsonObject(with: stateData) as? [String: Any])
    #expect(state["gameMode"] as? Bool == true)
    #expect(state["route"] as? String == "game")
    #expect(state["online"] as? Bool == true)
    #expect(state["canReturn"] as? Bool == true)

    // 3) 退出游戏模式：同一个监听服务与配对继续可用，语音恢复。
    service.setGameMode(false)
    #expect(!service.gameMode)
    let (restoredData, restoredResponse) = try await client.post(
        "api/ai/voice", body: gameVoiceWAV(), contentType: "audio/wav")
    #expect(restoredResponse.statusCode == 200)
    let restored = try #require(JSONSerialization.jsonObject(with: restoredData) as? [String: Any])
    #expect(restored["text"] as? String == "暂停")
    #expect(await spy.calls == 2)
}

// MARK: - HTTP route: entering game mode cancels an in-flight transcription

@MainActor
@Test(.timeLimit(.minutes(2)))
func enteringGameModeCancelsInflightVoiceAndRestoresAfterExit() async throws {
    let directory = try gameVoiceTempDirectory("game-voice-cancel-http")
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = try await startGameVoiceHTTPSClient(directory: directory)
    defer { client.stop() }
    let service = client.service
    service.aiHub.handler = { _, emit in emit(.done, "ok") }

    let marker = directory.appendingPathComponent("whisper-started.pid")
    let executable = directory.appendingPathComponent("whisper-slow")
    try writeGameVoiceScript(executable, "echo $$ > \"\(marker.path)\"\nexec /bin/sleep 30\n")
    let model = directory.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin")
    try Data([0]).write(to: model)
    let slow = LocalVoiceTranscriber(configuration: LocalVoiceConfiguration(
        executableURL: executable, modelURL: model, timeoutSeconds: 30))
    service.voiceTranscriber = slow

    let requestTask = Task {
        try await client.post("api/ai/voice", body: gameVoiceWAV(), contentType: "audio/wav")
    }
    var started = false
    for _ in 0..<200 {
        if FileManager.default.fileExists(atPath: marker.path) { started = true; break }
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(started, "fake whisper-cli should start for a normal voice request")
    guard started else { requestTask.cancel(); return }
    let pidText = (try? String(contentsOf: marker, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let pid = pid_t(pidText) ?? -1
    #expect(pid > 0)

    let clock = ContinuousClock.now
    service.setGameMode(true)
    let (data, response) = try await requestTask.value
    #expect(response.statusCode == 409)
    #expect(clock.duration(to: .now) < .seconds(5), "entering game mode must cancel whisper quickly")
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let error = try #require(object["error"] as? [String: Any])
    #expect(error["message"] as? String == CinemaRemoteService.gameModeVoiceDisabledMessage)
    #expect(service.gameMode && service.isRunning)

    // The whisper-cli process must actually be gone, not just detached from the response.
    var gone = false
    for _ in 0..<100 {
        if pid > 0, kill(pid, 0) != 0, errno == ESRCH { gone = true; break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(gone, "whisper-cli process must be terminated when game mode begins")

    // Leaving game mode restores the voice route with a fresh transcriber.
    let spy = GameVoiceSpy(reply: "继续")
    service.voiceTranscriber = spy
    service.setGameMode(false)
    #expect(!service.gameMode)
    let (okData, okResponse) = try await client.post(
        "api/ai/voice", body: gameVoiceWAV(), contentType: "audio/wav")
    #expect(okResponse.statusCode == 200)
    let ok = try #require(JSONSerialization.jsonObject(with: okData) as? [String: Any])
    #expect(ok["text"] as? String == "继续")
    #expect(await spy.calls == 1)
}
