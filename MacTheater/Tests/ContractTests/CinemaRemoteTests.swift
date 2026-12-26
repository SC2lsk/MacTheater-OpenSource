// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import M14Ops
import M13Shell
import Testing

@Test func remoteWebSocketServerFramesAreNeverMasked() throws {
    #expect(RemoteWebSocketCodec.serverFrame(payload: Data("hi".utf8), opcode: .text) == Data([0x81, 0x02, 0x68, 0x69]))
    #expect(RemoteWebSocketCodec.serverFrame(payload: Data([1, 2, 3]), opcode: .binary) == Data([0x82, 0x03, 1, 2, 3]))
    let ping = RemoteWebSocketCodec.serverFrame(payload: Data("p".utf8), opcode: .ping)
    #expect(ping.first == 0x89)
    #expect(ping[1] == 0x01)
}

@Test func remoteWebSocketClientFramesRoundTripAcrossLengthBranches() throws {
    for count in [0, 1, 125, 126, 255, 65_535, 65_536, 100_000] {
        let payload = Data((0..<count).map { UInt8($0 & 0xff) })
        let frame = RemoteWebSocketCodec.clientFrame(payload: payload, opcode: .binary)
        var input = frame
        let consumed = try RemoteWebSocketCodec.consume(from: &input)
        let decoded = try #require(consumed)
        #expect(decoded.fin)
        #expect(decoded.opcode == .binary)
        #expect(decoded.payload == payload)
        #expect(input.isEmpty)
    }
}

@Test func remoteWebSocketRejectsUnmaskedClientAndOversizedFrames() {
    var unmasked = Data([0x81, 0x01, 0x68])
    #expect(throws: CinemaRemoteError.self) { try RemoteWebSocketCodec.consume(from: &unmasked) }
    var oversized = Data([0x81, 0x7f, 0, 0, 0, 0, 0, 0x20, 0, 0])
    #expect(throws: CinemaRemoteError.self) { try RemoteWebSocketCodec.consume(from: &oversized) }
}

@Test func remoteCommandsAreCodableAndValidated() throws {
    let commands: [CinemaRemoteCommand] = [
        .action("confirm"), .pointer(x: 0.25, y: 0.75, phase: "began"), .tap(x: 0.4, y: 0.6),
        .text("中文😀", backspaces: 2), .seek(-10_000), .volumeDelta(0.05),
        .setPhoneMuted(true), .setMacMuted(false)
    ]
    for command in commands {
        let data = try JSONEncoder().encode(command)
        let decoded = try JSONDecoder().decode(CinemaRemoteCommand.self, from: data)
        #expect(decoded == command)
        #expect(try decoded.validated() == command)
    }
    // Every action the phone page can send stays accepted (including pressEnter).
    for action in ["up", "down", "left", "right", "confirm", "back", "menu",
                   "playPause", "stop", "subtitle", "audioTrack", "openSettings", "settings", "pressEnter"] {
        let encoded = try JSONEncoder().encode(CinemaRemoteCommand.action(action))
        #expect(try JSONDecoder().decode(CinemaRemoteCommand.self, from: encoded).validated() == .action(action))
    }
    // Dead protocol surface removed (R2-P3-01): the page sends neither "submit" nor setMode.
    #expect(throws: CinemaRemoteError.self) { try CinemaRemoteCommand.action("arbitrary").validated() }
    #expect(throws: CinemaRemoteError.self) { try CinemaRemoteCommand.action("submit").validated() }
    #expect(throws: CinemaRemoteError.self) {
        try JSONDecoder().decode(CinemaRemoteCommand.self, from: Data(#"{"type":"setMode","mode":"video"}"#.utf8))
    }
    #expect(throws: CinemaRemoteError.self) { try CinemaRemoteCommand.pointer(x: .nan, y: 0, phase: "began").validated() }
    #expect(throws: CinemaRemoteError.self) { try CinemaRemoteCommand.text("bad\u{0000}", backspaces: 0).validated() }
}

/// 1.3.1：手机点按命令 `{"type":"tap","x":..,"y":..}` 的线格式、合法边界与拒绝条件。
@Test func remoteTapCommandValidationAndWireFormat() throws {
    // 编码形状：type=tap、x/y 为归一化坐标，不带 pointer 的 phase 字段。
    let tap = CinemaRemoteCommand.tap(x: 0.25, y: 0.75)
    let encoded = try JSONEncoder().encode(tap)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(object["type"] as? String == "tap")
    #expect((object["x"] as? Double) == 0.25)
    #expect((object["y"] as? Double) == 0.75)
    #expect(object["phase"] == nil)
    let decoded = try JSONDecoder().decode(CinemaRemoteCommand.self, from: encoded)
    #expect(decoded == tap)
    #expect(try decoded.validated() == tap)

    // 页面直接 POST 的原始 JSON，四个角（0/1 边界）都合法且往返一致。
    for (x, y) in [(0.0, 0.0), (0.0, 1.0), (1.0, 0.0), (1.0, 1.0), (0.5, 0.5)] {
        let raw = Data(#"{"type":"tap","x":\#(x),"y":\#(y),"requestID":"r1"}"#.utf8)
        let command = try JSONDecoder().decode(CinemaRemoteCommand.self, from: raw)
        #expect(command == .tap(x: x, y: y))
        #expect(try command.validated() == command)
    }

    // 越界 / 非有限值拒绝（与 pointer 相同的 0...1 约束）。
    for bad in [CinemaRemoteCommand.tap(x: -0.01, y: 0.5), .tap(x: 1.01, y: 0.5),
                .tap(x: 0.5, y: -0.01), .tap(x: 0.5, y: 1.01),
                .tap(x: .nan, y: 0.5), .tap(x: 0.5, y: .nan),
                .tap(x: .infinity, y: 0.5), .tap(x: 0.5, y: -.infinity)] {
        #expect(throws: CinemaRemoteError.self) { try bad.validated() }
    }
    // 缺字段 / 类型错误 / 未知 type 拒绝解码。
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(CinemaRemoteCommand.self, from: Data(#"{"type":"tap","x":0.5}"#.utf8))
    }
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(CinemaRemoteCommand.self, from: Data(#"{"type":"tap","x":0.5,"y":"0.5"}"#.utf8))
    }
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(CinemaRemoteCommand.self, from: Data(#"{"type":"tap","y":0.5}"#.utf8))
    }
}

/// 1.3.1：`RemoteGesture.tap` 受保护（.control），队列满时淘汰旧 seek 而非丢 tap；tap 不合并。
@MainActor @Test func remoteTapGestureIsProtectedInQueue() async {
    let queue = RemoteGestureQueue.gestures()
    for index in 0..<64 { #expect(queue.enqueue(.seek(Int64(index))) == .enqueued) }
    #expect(queue.count == 64)
    for index in 0..<8 {
        #expect(queue.enqueue(.tap(x: Double(index) / 10, y: 0.5)) == .enqueued)
    }
    // 受保护 tap 淘汰最旧 seek：队列仍为 64，tap 全部保留且位于队尾。
    #expect(queue.count == 64)
    var drained: [RemoteGesture] = []
    while queue.count > 0 {
        guard let gesture = await queue.next() else { break }
        drained.append(gesture)
    }
    #expect(drained.count == 64)
    let taps = drained.compactMap { gesture -> (Double, Double)? in
        if case .tap(let x, let y) = gesture { return (x, y) }
        return nil
    }
    #expect(taps.count == 8)
    #expect(taps.first?.0 == 0.0 && taps.last?.0 == 0.7 && taps.allSatisfy { $0.1 == 0.5 })
    let seeks = drained.compactMap { gesture -> Int64? in
        if case .seek(let delta) = gesture { return delta }
        return nil
    }
    #expect(seeks.count == 56)
    #expect(!seeks.contains(0) && !seeks.contains(7) && seeks.contains(8) && seeks.contains(63))

    // tap 是控制事件，不参与 drag 合并：连续两个 tap 都保留且顺序不变。
    let small = RemoteGestureQueue.gestures()
    #expect(small.enqueue(.tap(x: 0.1, y: 0.2)) == .enqueued)
    #expect(small.enqueue(.tap(x: 0.3, y: 0.4)) == .enqueued)
    #expect(small.count == 2)
    var ordered: [RemoteGesture] = []
    while small.count > 0 { if let gesture = await small.next() { ordered.append(gesture) } }
    #expect(ordered.count == 2)
    if case .tap(let x0, let y0) = ordered[0] { #expect(x0 == 0.1 && y0 == 0.2) } else { Issue.record("first is not tap") }
    if case .tap(let x1, let y1) = ordered[1] { #expect(x1 == 0.3 && y1 == 0.4) } else { Issue.record("second is not tap") }
}

@MainActor @Test func remoteStoreRoundTripsDatesAndDeviceIdentity() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("store.json")
    let store = try CinemaRemoteStore(fileURL: file)
    let token = "synthetic-token"
    let device = CinemaRemoteDevice(name: "测试手机", tokenSHA256: CinemaRemoteStoreData.tokenDigest(token))
    try store.update { data in data.devices.append(device) }
    let reloaded = try CinemaRemoteStore(fileURL: file)
    #expect(reloaded.value.devices.count == 1)
    #expect(reloaded.value.devices[0].id == device.id)
    #expect(reloaded.value.devices[0].name == "测试手机")
    #expect(reloaded.value.devices[0].pairedAt == device.pairedAt)
    #expect(reloaded.value.devices[0].lastSeenAt == device.lastSeenAt)
    #expect(reloaded.value.devices[0].tokenSHA256 == CinemaRemoteStoreData.tokenDigest(token))
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@MainActor @Test func remoteStoreRejectsUnsupportedSchemaWithoutOverwriting() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-schema-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("store.json")
    let original = Data(#"{"schemaVersion":99,"settings":{"enabled":false,"port":47808,"macMuted":false},"devices":[]}"#.utf8)
    try original.write(to: file)
    #expect(throws: CinemaRemoteError.self) { try CinemaRemoteStore(fileURL: file) }
    #expect(try Data(contentsOf: file) == original)
}

@Test func remotePointerUsesLogicalPointsAndTopLeftOrigin() throws {
    let size = CGSize(width: 1280, height: 720)
    #expect(RemoteGesture.point(x: 0, y: 0, in: size) == NSPoint(x: 0, y: 720))
    #expect(RemoteGesture.point(x: 1, y: 1, in: size) == NSPoint(x: 1280, y: 0))
    #expect(RemoteGesture.point(x: 0.5, y: 0.5, in: size) == NSPoint(x: 640, y: 360))
    #expect(RemoteGesture.point(x: -0.01, y: 0.5, in: size) == nil)
    #expect(RemoteGesture.point(x: 0.5, y: .nan, in: size) == nil)
    #expect(RemoteGesture.point(x: 0.5, y: 0.5, in: CGSize.zero) == nil)
    let crop = CGRect(x: 10, y: 20, width: 100, height: 80)
    #expect(RemoteGesture.point(x: 0, y: 0, in: crop) == NSPoint(x: 10, y: 100))
    #expect(RemoteGesture.point(x: 1, y: 1, in: crop) == NSPoint(x: 110, y: 20))
    #expect(RemoteGesture.point(x: 0.5, y: 0.5, in: crop) == NSPoint(x: 60, y: 60))
}

@MainActor @Test func remoteStoreReadsLegacyISO8601Dates() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-legacy-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("store.json")
    let legacy = Data(#"{"schemaVersion":1,"settings":{"enabled":false,"port":47808,"macMuted":false},"devices":[{"id":"00000000-0000-0000-0000-000000000001","name":"旧手机","tokenSHA256":"abc","pairedAt":"2026-12-16T10:33:39Z","lastSeenAt":"2026-12-16T10:33:39.123Z","enabled":true,"muted":false}]}"#.utf8)
    try legacy.write(to: file)
    let store = try CinemaRemoteStore(fileURL: file)
    #expect(store.value.devices.count == 1)
    #expect(store.value.devices[0].name == "旧手机")
    #expect(abs(store.value.devices[0].lastSeenAt.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) - 0.123) < 0.0001)
}

@MainActor @Test func remoteMacMuteUsesSuccessContractInBothDirections() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-mute-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = try CinemaRemoteService(store: CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json")))
    var calls: [Bool] = []
    service.macMuteHandler = { muted async -> Bool in calls.append(muted); return true }
    #expect(await service.setMacMuted(true))
    #expect(service.macMuted)
    #expect(await service.setMacMuted(true))
    #expect(await service.setMacMuted(false))
    #expect(!service.macMuted)
    #expect(calls == [true, true, false])
    #expect(!service.store.value.settings.macMuted)
}

@Test func remoteCaptureSegmentCarriesRecordingIdentityAndSequence() {
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let segment = RemoteScreenCaptureSegment(kind: .initialization, data: Data([0xaa, 0xbb]), sequence: 0x01020304, recordingID: id)
    let encoded = RemoteScreenCapture.encodeSegment(segment)
    #expect(encoded.count == 23)
    #expect(encoded.first == 2)
    #expect(Array(encoded[1..<17]) == withUnsafeBytes(of: id.uuid) { Array($0) })
    #expect(Array(encoded[17..<21]) == [1, 2, 3, 4])
    #expect(Array(encoded[21...]) == [0xaa, 0xbb])
}

@Test func remoteWebSocketAcceptMatchesRFC6455Vector() {
    #expect(RemoteWebSocketCodec.webSocketAccept(key: "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    #expect(RemoteWebSocketCodec.acceptance(key: "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
}

@MainActor @Test func remoteCapturePayloadKeepsJPEGAndMP4ContractsDistinct() {
    let jpeg = Data([0xff, 0xd8, 0xff, 0xe0, 0x42])
    #expect(CinemaRemoteService.capturePayload(kind: 1, data: jpeg) == Data([1] + jpeg))
    #expect(CinemaRemoteService.jpegPayload(jpeg) == Data([1] + jpeg))
    let mp4 = Data([2, 0xaa, 0xbb])
    #expect(CinemaRemoteService.capturePayload(kind: 2, data: mp4) == mp4)
    #expect(CinemaRemoteService.capturePayload(kind: 9, data: jpeg) == nil)
}

@MainActor @Test func remoteHostNormalizationAcceptsBracketedIPv6AndRejectsWrongPort() {
    #expect(CinemaRemoteService.normalizedHost("[::1]:47808") == "::1")
    #expect(CinemaRemoteService.normalizedHost("[fe80::1%en0]:47808") == "fe80::1%en0")
    #expect(CinemaRemoteService.normalizedHost("192.0.2.2:47808") == "192.0.2.2")
    #expect(CinemaRemoteService.normalizedHost("192.0.2.2:47999", port: 47808) == nil)
    #expect(CinemaRemoteService.normalizedHost("evil.test:47808") == "evil.test")
    // R2-NET-07: non-canonical IPv6 is compared canonically, Host values with a path/userinfo are
    // rejected, and only this machine's own `.local` name is accepted as a local alias.
    #expect(CinemaRemoteService.normalizedHost("[0:0:0:0:0:0:0:1]:47808") == "::1")
    #expect(CinemaRemoteService.normalizedHost("0:0:0:0:0:0:0:1") == "::1")
    #expect(CinemaRemoteService.normalizedHost("127.0.0.1:47808/") == nil)
    #expect(CinemaRemoteService.normalizedHost("127.0.0.1:47808/foo") == nil)
    #expect(CinemaRemoteService.normalizedHost("user@127.0.0.1:47808") == nil)
    #expect(CinemaRemoteService.normalizedHost("[127.0.0.1]:47808") == nil)
    #expect(CinemaRemoteService.isAllowedLANHost("[::1]:47808", port: 47808))
    #expect(CinemaRemoteService.isAllowedLANHost("[0:0:0:0:0:0:0:1]:47808", port: 47808))
    #expect(!CinemaRemoteService.isAllowedLANHost("127.0.0.1:47808/", port: 47808))
    #expect(!CinemaRemoteService.isAllowedLANHost("[::1]:47808/", port: 47808))
    #expect(!CinemaRemoteService.isAllowedLANHost("evil.local:47808", port: 47808))
    let localName = ProcessInfo.processInfo.hostName.lowercased()
    if localName.hasSuffix(".local") {
        #expect(CinemaRemoteService.isAllowedLANHost("\(localName):47808", port: 47808))
        #expect(!CinemaRemoteService.isAllowedLANHost("\(localName):47999", port: 47808))
    }
    #expect(CinemaRemoteService.validatedPairURL(address: "0:0:0:0:0:0:0:1", port: 47808)?.absoluteString == "http://[::1]:47808/pair")
}

/// Starts a real listener on a currently unused port so JPEG cache tests exercise the running
/// service instead of bypassing `isRunning` (R2-NET-04).
@MainActor
private func startRemoteTestService(store: CinemaRemoteStore) async throws -> CinemaRemoteService {
    var lastError: (any Error)?
    for _ in 0..<6 {
        let service = try CinemaRemoteService(store: store, port: UInt16.random(in: 48_500...60_000))
        do { try await service.start(); return service }
        catch { lastError = error }
    }
    throw lastError ?? CinemaRemoteError.listenFailed
}

@MainActor @Test func gameModeBlocksCapturedAndFallbackFrames() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-game-\(UUID())")
    let service = try await startRemoteTestService(store: CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json")))
    defer { service.stop(persistEnabled: false); try? FileManager.default.removeItem(at: directory) }
    let jpeg = Data([0xff, 0xd8, 0x01])
    service.ingestCaptureFrame(1, jpeg)
    #expect(await service.currentJPEG() == jpeg)
    service.snapshotHandler = { jpeg }
    service.setGameMode(true)
    service.ingestCaptureFrame(1, jpeg)
    service.setRemoteStreaming(true)
    #expect(service.isRunning)
    #expect(await service.currentJPEG() == nil)
    #expect(service.currentInitializationSegment() == nil)
    service.snapshotHandler = nil
    service.setGameMode(false)
    #expect(await service.currentJPEG() == nil)
    service.ingestCaptureFrame(1, jpeg)
    #expect(await service.currentJPEG() == jpeg)
}

@MainActor @Test func remoteJPEGIngestCachesRawFrameForSnapshot() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-jpeg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    let service = try await startRemoteTestService(store: store)
    defer { service.stop(persistEnabled: false) }
    #expect(service.isRunning)
    // R2-NET-05: init replay is gated on playback being active and on the capture side's
    // current recording; no service-side cache can supply one in this harness.
    #expect(service.currentInitializationSegment() == nil)
    service.setPlaybackActive(true)
    #expect(service.currentInitializationSegment() == nil)
    service.setPlaybackActive(false)
    // Oversized frames fail the 8MiB size check and are never cached (R2-NET-04).
    service.ingestCaptureFrame(1, Data(count: 8 * 1024 * 1024))
    #expect(await service.currentJPEG() == nil)
    let jpeg = Data([0xff, 0xd8, 0xff, 0xe0, 0x42])
    service.ingestCaptureFrame(1, jpeg)
    #expect(await service.currentJPEG() == jpeg)
    #expect(service.allowedHost("[::1]:\(service.port)"))
    #expect(!service.allowedHost("example.com:\(service.port)"))
    #expect(!service.allowedHost("127.0.0.1:\(service.port)/"))
    // stop() clears the cache; a frame arriving while stopped is never cached.
    service.stop(persistEnabled: false)
    #expect(await service.currentJPEG() == nil)
    service.ingestCaptureFrame(1, Data([0xff, 0xd8, 0xff, 0xe0, 0x43]))
    #expect(await service.currentJPEG() == nil)
    // A restarted service serves nothing until a fresh frame arrives, then replaces the cache.
    try await Task.sleep(for: .milliseconds(150))
    try await service.start()
    #expect(await service.currentJPEG() == nil)
    let fresh = Data([0xff, 0xd8, 0xff, 0xe0, 0x44])
    service.ingestCaptureFrame(1, fresh)
    #expect(await service.currentJPEG() == fresh)
    // The optional async provider stays usable as a fallback when no live frame is cached.
    service.stop(persistEnabled: false)
    service.snapshotHandler = { jpeg }
    #expect(await service.currentJPEG() == jpeg)
}

// MARK: - 1.3.6 触摸板 cursorMove：服务层分类、HTTP 回执与连续档限流

/// 真实监听端口上的手机客户端：已完成 `/api/pair/redeem` 配对，用于 HTTP 命令往返验证。
@MainActor
private struct PairedRemoteTestClient {
    let service: CinemaRemoteService
    let session: URLSession
    let base: URL
    let cookie: String

    func post(_ path: String, body: Data) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.httpBody = body
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return (data, http)
    }

    func stop() {
        service.stop(persistEnabled: false)
        session.invalidateAndCancel()
    }
}

/// 启动临时端口服务并通过真实 `/api/pair/redeem` 配对一台测试手机。
@MainActor
private func startPairedRemoteTestClient(in directory: URL) async throws -> PairedRemoteTestClient {
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    let service = try await startRemoteTestService(store: store)
    let base = URL(string: "http://127.0.0.1:\(service.port)")!
    let session = URLSession(configuration: .ephemeral)
    do {
        let nonce = try #require(service.ensurePairingCode())
        var request = URLRequest(url: base.appendingPathComponent("api/pair/redeem"))
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["nonce": nonce, "deviceName": "回归测试手机"])
        request.timeoutInterval = 10
        let (_, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        let headers = http.allHeaderFields
        let setCookie = (headers["Set-Cookie"] as? String)
            ?? headers.first { ($0.key as? String)?.lowercased() == "set-cookie" }.flatMap { $0.value as? String }
        let cookie = try #require(setCookie?.split(separator: ";").first.map(String.init))
        #expect(cookie.hasPrefix("mt_remote="))
        return PairedRemoteTestClient(service: service, session: session, base: base, cookie: cookie)
    } catch {
        service.stop(persistEnabled: false)
        session.invalidateAndCancel()
        throw error
    }
}

/// 1.3.6：经真实监听端口 POST `cursorMove`：requestID 原样回带 ack、命令原样交给 commandHandler；
/// 越界值在 `validated()` 阶段以 400 拒绝且不触达 handler。
@MainActor @Test(.timeLimit(.minutes(1))) func remoteCursorMoveHTTPForwardsCommandAndEchoesRequestID() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-cursor-http-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = try await startPairedRemoteTestClient(in: directory)
    defer { client.stop() }
    var received: [CinemaRemoteCommand] = []
    client.service.commandHandler = { command in received.append(command); return true }

    let body = Data(#"{"type":"cursorMove","dx":0.5,"dy":-0.25,"requestID":"cm-1"}"#.utf8)
    let (data, response) = try await client.post("api/action", body: body)
    #expect(response.statusCode == 200)
    let ack = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(ack["type"] as? String == "ack")
    #expect(ack["ok"] as? Bool == true)
    #expect(ack["requestID"] as? String == "cm-1")
    #expect(received == [.cursorMove(dx: 0.5, dy: -0.25)])

    // ±4 边界经 HTTP 同样合法并原样送达。
    let boundary = Data(#"{"type":"cursorMove","dx":-4,"dy":4,"requestID":"cm-2"}"#.utf8)
    let (boundaryData, boundaryResponse) = try await client.post("api/action", body: boundary)
    #expect(boundaryResponse.statusCode == 200)
    let boundaryAck = try #require(JSONSerialization.jsonObject(with: boundaryData) as? [String: Any])
    #expect(boundaryAck["requestID"] as? String == "cm-2")
    #expect(received.last == .cursorMove(dx: -4, dy: 4))

    // 越界：解码后 validated() 抛错 → 400，不触达 commandHandler。
    for bad in [#"{"type":"cursorMove","dx":4.0001,"dy":0,"requestID":"bad-1"}"#,
                #"{"type":"cursorMove","dx":0,"dy":-5,"requestID":"bad-2"}"#] {
        let (_, badResponse) = try await client.post("api/action", body: Data(bad.utf8))
        #expect(badResponse.statusCode == 400)
    }
    #expect(received.count == 2)
}

/// 1.3.6：连续档限流（3600 次/分钟）覆盖 cursorMove —— 同一设备连续 241 条 cursorMove 全部 200；
/// 若被误归入离散档（240 次/分钟），第 241 条会得到 429。
@MainActor @Test(.timeLimit(.minutes(2))) func remoteCursorMoveBypassesDiscreteRateLimit() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-cursor-rate-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = try await startPairedRemoteTestClient(in: directory)
    defer { client.stop() }
    var handled = 0
    client.service.commandHandler = { command in
        if case .cursorMove = command { handled += 1 }
        return true
    }
    let body = Data(#"{"type":"cursorMove","dx":0.01,"dy":0,"requestID":"burst"}"#.utf8)
    var statuses: [Int] = []
    for _ in 0..<241 {
        let (_, response) = try await client.post("api/action", body: body)
        statuses.append(response.statusCode)
    }
    #expect(statuses.filter { $0 == 200 }.count == 241)
    #expect(statuses.allSatisfy { $0 == 200 })
    #expect(handled == 241)
}
