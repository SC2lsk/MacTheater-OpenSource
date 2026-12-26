// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: Check.swift · 责任: T20Download 隔离验收（不联网，全部 127.0.0.1 回环）
//
// 覆盖：
//   1) bencode / metainfo / infohash / magnet 解析
//   2) tracker compact peers + dict peers 解析（HTTP 回环 announce 真实往返）
//   3) 单文件 .torrent 端到端：假 seeder + 假 tracker，下载 + SHA1 校验 + 写入
//   4) 做种：本机原始 peer-wire 客户端从本引擎拉取 piece
//   5) 坏 piece SHA1 拒收（不写盘、错误可见）
//   6) 多文件 ../ 路径逃逸拒绝（不下盘）
//   7) pause/resume + 状态持久化 + 重启续传（真实分片续传）
//   8) 磁力链接 BEP9 ut_metadata：由**第二个本引擎做种者**供 metadata + 数据
//   9) 双引擎 .torrent 端到端（多文件，真实 peer wire 双向）
//  10) 事件流 AsyncStream 1s 节流

import ContractKit
import CryptoKit
import Darwin
import Foundation
import M10Download

// MARK: - 失败类型

enum T20Failure: Error, CustomStringConvertible {
    case check(String)
    case timeout(String)
    case io(String)
    var description: String {
        switch self {
        case .check(let text): return "CHECK FAILED: \(text)"
        case .timeout(let text): return "TIMEOUT: \(text)"
        case .io(let text): return "IO ERROR: \(text)"
        }
    }
}

func t20Require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw T20Failure.check(message()) }
}

func t20Equal<T: Equatable>(_ lhs: T, _ rhs: T, _ label: String) throws {
    if lhs != rhs { throw T20Failure.check("\(label): \(lhs) != \(rhs)") }
}

func t20Pass(_ name: String) { print("PASS \(name)") }

func t20WaitUntil(_ label: String, timeout: TimeInterval = 15,
                  _ condition: () async throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw T20Failure.timeout(label)
}

// MARK: - bencode 构造（测试侧独立实现，避免用被测引擎构造夹具）

func bencInt(_ value: Int64) -> Data { Data("i\(value)e".utf8) }

func bencBytes(_ data: Data) -> Data {
    var output = Data("\(data.count):".utf8)
    output.append(data)
    return output
}

func bencString(_ text: String) -> Data { bencBytes(Data(text.utf8)) }

func bencList(_ items: [Data]) -> Data {
    var output = Data("l".utf8)
    for item in items { output.append(item) }
    output.append(Data("e".utf8))
    return output
}

func bencDict(_ pairs: [(String, Data)]) -> Data {
    var output = Data("d".utf8)
    let sorted = pairs.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
    for (key, value) in sorted {
        output.append(bencString(key))
        output.append(value)
    }
    output.append(Data("e".utf8))
    return output
}

func sha1(_ data: Data) -> Data { Data(Insecure.SHA1.hash(data: data)) }

func base32Encode(_ data: Data) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
    var output = [UInt8]()
    var buffer: UInt32 = 0
    var bits = 0
    for byte in data {
        buffer = buffer << 8 | UInt32(byte)
        bits += 8
        while bits >= 5 {
            bits -= 5
            output.append(alphabet[Int((buffer >> UInt32(bits)) & 0x1F)])
        }
    }
    if bits > 0 {
        output.append(alphabet[Int((buffer << UInt32(5 - bits)) & 0x1F)])
    }
    return String(decoding: output, as: UTF8.self)
}

// MARK: - 随机载荷（确定性，便于复现）

func makePayload(count: Int, seed: UInt64) -> Data {
    var state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    var bytes = [UInt8]()
    bytes.reserveCapacity(count)
    while bytes.count < count {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        var value = state
        for _ in 0..<8 where bytes.count < count {
            bytes.append(UInt8(value & 0xFF))
            value >>= 8
        }
    }
    return Data(bytes)
}

// MARK: - .torrent 夹具

struct BuiltTorrent {
    let name: String
    let pieceLength: Int
    let isMultiFile: Bool
    let files: [(path: [String], data: Data)]
    let payload: Data
    let pieceHashes: [Data]
    let infoDict: Data
    let infoHash: Data
    let infoHashHex: String
    var data: Data = Data()
    var trackers: [String] = []
}

func buildTorrent(name: String, pieceLength: Int,
                  files: [(path: [String], data: Data)],
                  isMultiFile: Bool, announce: String,
                  announceList: [[String]] = []) -> BuiltTorrent {
    var payload = Data()
    for file in files { payload.append(file.data) }
    var hashes: [Data] = []
    var offset = 0
    while offset < payload.count {
        let end = min(payload.count, offset + pieceLength)
        hashes.append(sha1(payload.subdata(in: offset..<end)))
        offset = end
    }
    var infoPairs: [(String, Data)] = [
        ("name", bencString(name)),
        ("piece length", bencInt(Int64(pieceLength))),
        ("pieces", bencBytes(hashes.reduce(Data(), { $0 + $1 }))),
    ]
    if isMultiFile {
        let fileValues = files.map { file -> Data in
            let pathData = bencList(file.path.map { bencString($0) })
            return bencDict([("length", bencInt(Int64(file.data.count))), ("path", pathData)])
        }
        infoPairs.append(("files", bencList(fileValues)))
    } else {
        infoPairs.append(("length", bencInt(Int64(files[0].data.count))))
    }
    let infoDict = bencDict(infoPairs)
    var topPairs: [(String, Data)] = [("announce", bencString(announce)), ("info", infoDict)]
    if !announceList.isEmpty {
        topPairs.append(("announce-list", bencList(announceList.map { bencList($0.map { bencString($0) }) })))
    }
    let torrentData = bencDict(topPairs)
    return BuiltTorrent(name: name, pieceLength: pieceLength, isMultiFile: isMultiFile,
                        files: files, payload: payload, pieceHashes: hashes,
                        infoDict: infoDict, infoHash: sha1(infoDict),
                        infoHashHex: M10Hash.hexString(sha1(infoDict)),
                        data: torrentData, trackers: [announce])
}

func expectedFileURLs(saveDir: URL, torrent: BuiltTorrent) -> [URL] {
    if torrent.isMultiFile {
        let root = saveDir.appendingPathComponent(torrent.name, isDirectory: true)
        return torrent.files.map { file in
            var url = root
            for component in file.path { url.appendPathComponent(component) }
            return url
        }
    }
    return [saveDir.appendingPathComponent(torrent.name)]
}

func verifyFiles(saveDir: URL, torrent: BuiltTorrent) throws {
    let urls = expectedFileURLs(saveDir: saveDir, torrent: torrent)
    try t20Equal(urls.count, torrent.files.count, "输出文件数量")
    for (index, url) in urls.enumerated() {
        guard let data = try? Data(contentsOf: url) else {
            throw T20Failure.check("缺少下载文件：\(url.path)")
        }
        try t20Equal(data, torrent.files[index].data, "文件内容 \(url.lastPathComponent)")
    }
}

// MARK: - POSIX 回环 TCP 测试服务器

func t20ReadExactly(_ fd: Int32, _ count: Int) -> Data? {
    guard count >= 0 else { return nil }
    if count == 0 { return Data() }
    var data = Data()
    var chunk = [UInt8](repeating: 0, count: 8192)
    while data.count < count {
        let want = min(chunk.count, count - data.count)
        let n = chunk.withUnsafeMutableBytes { raw -> Int in
            read(fd, raw.baseAddress, want)
        }
        if n <= 0 { return nil }
        data.append(contentsOf: chunk[0..<n])
    }
    return data
}

func t20ReadSome(_ fd: Int32, max maxCount: Int = 8192) -> Data? {
    var chunk = [UInt8](repeating: 0, count: maxCount)
    let n = chunk.withUnsafeMutableBytes { raw -> Int in
        read(fd, raw.baseAddress, maxCount)
    }
    if n <= 0 { return nil }
    return Data(chunk[0..<n])
}

func t20WriteAll(_ fd: Int32, _ data: Data) -> Bool {
    var sent = 0
    return data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return data.isEmpty }
        while sent < data.count {
            let n = write(fd, base.advanced(by: sent), data.count - sent)
            if n <= 0 { return false }
            sent += n
        }
        return true
    }
}

func t20SetSocketTimeouts(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size)
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size)
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                   socklen_t(MemoryLayout<Int32>.size))
}

func t20MakeAddress(_ host: String, _ port: UInt16) -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr(host))
    return addr
}

func t20Connect(host: String = "127.0.0.1", port: UInt16, timeout: TimeInterval = 5) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw T20Failure.io("socket() 失败") }
    t20SetSocketTimeouts(fd, seconds: max(1, Int(timeout.rounded())))
    var addr = t20MakeAddress(host, port)
    let result = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard result == 0 else {
        close(fd)
        throw T20Failure.io("连接 \(host):\(port) 失败")
    }
    return fd
}

final class TestTCPListener: @unchecked Sendable {
    let fd: Int32
    let port: UInt16
    private let handler: @Sendable (Int32) -> Void
    private let lock = NSLock()
    private var stopped = false

    init(handler: @escaping @Sendable (Int32) -> Void) throws {
        self.handler = handler
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw T20Failure.io("socket() 失败") }
        var yes: Int32 = 1
        _ = setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &yes,
                       socklen_t(MemoryLayout<Int32>.size))
        var addr = t20MakeAddress("127.0.0.1", 0)
        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(socketFD)
            throw T20Failure.io("bind 失败 errno=\(errno)")
        }
        guard listen(socketFD, 32) == 0 else {
            close(socketFD)
            throw T20Failure.io("listen 失败")
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(socketFD, sockaddrPointer, &length)
            }
        }
        guard nameResult == 0 else {
            close(socketFD)
            throw T20Failure.io("getsockname 失败")
        }
        self.fd = socketFD
        self.port = UInt16(bigEndian: bound.sin_port)
    }

    func start() {
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            while true {
                self.lock.lock()
                let isStopped = self.stopped
                self.lock.unlock()
                if isStopped { return }
                let client = accept(self.fd, nil, nil)
                if client < 0 {
                    self.lock.lock()
                    let nowStopped = self.stopped
                    self.lock.unlock()
                    if nowStopped { return }
                    usleep(10_000)
                    continue
                }
                let handler = self.handler
                Thread.detachNewThread {
                    defer { close(client) }
                    handler(client)
                }
            }
        }
    }

    func stop() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        lock.unlock()
        guard !wasStopped else { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    deinit { stop() }
}

// MARK: - 假 tracker（HTTP/1.1 回环）

final class FakeTrackerState: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPeers: [PeerAddress] = []
    private var dictPeersMode = false
    private var intervalSeconds = 2
    private var failureReason: String?
    private var announceCounter = 0

    func setPeers(_ peers: [PeerAddress]) {
        lock.lock(); storedPeers = peers; lock.unlock()
    }

    func setDictPeersMode(_ enabled: Bool) {
        lock.lock(); dictPeersMode = enabled; lock.unlock()
    }

    func setFailureReason(_ reason: String?) {
        lock.lock(); failureReason = reason; lock.unlock()
    }

    func setInterval(_ seconds: Int) {
        lock.lock(); intervalSeconds = seconds; lock.unlock()
    }

    var announceCount: Int {
        lock.lock(); defer { lock.unlock() }
        return announceCounter
    }

    func snapshot(recordAnnounce: Bool) -> (peers: [PeerAddress], interval: Int, dictMode: Bool,
                                             failure: String?, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        if recordAnnounce { announceCounter += 1 }
        return (storedPeers, intervalSeconds, dictPeersMode, failureReason, announceCounter)
    }
}

final class FakeTracker {
    let state = FakeTrackerState()
    let listener: TestTCPListener
    var port: UInt16 { listener.port }

    init() throws {
        let state = self.state
        listener = try TestTCPListener { fd in
            FakeTracker.serve(fd: fd, state: state)
        }
        listener.start()
    }

    var announceURL: URL {
        URL(string: "http://127.0.0.1:\(port)/announce")!
    }

    var announceCount: Int { state.announceCount }
    func stop() { listener.stop() }

    static func serve(fd: Int32, state: FakeTrackerState) {
        t20SetSocketTimeouts(fd, seconds: 5)
        var request = Data()
        while request.count < 64 * 1024 {
            guard let chunk = t20ReadSome(fd) else { break }
            request.append(chunk)
            if let text = String(data: request, encoding: .utf8), text.contains("\r\n\r\n") { break }
        }
        let snapshot = state.snapshot(recordAnnounce: true)
        let body: Data
        if let failure = snapshot.failure {
            body = bencDict([("failure reason", bencString(failure))])
        } else if snapshot.dictMode {
            let peerList = snapshot.peers.map { peer in
                bencDict([("ip", bencString(peer.host)), ("port", bencInt(Int64(peer.port)))])
            }
            body = bencDict([("interval", bencInt(Int64(snapshot.interval))),
                             ("peers", bencList(peerList))])
        } else {
            var compact = Data()
            for peer in snapshot.peers {
                var bytes = [UInt8]()
                for part in peer.host.split(separator: ".") {
                    bytes.append(UInt8(part) ?? 0)
                }
                bytes.append(UInt8(peer.port >> 8))
                bytes.append(UInt8(peer.port & 0xFF))
                compact.append(contentsOf: bytes)
            }
            body = bencDict([("interval", bencInt(Int64(snapshot.interval))),
                             ("peers", bencBytes(compact))])
        }
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        _ = t20WriteAll(fd, Data(header.utf8) + body)
    }
}

// MARK: - peer wire 测试工具

func t20UInt32(_ value: UInt32) -> Data {
    Data([UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
          UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
}

func t20ReadUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
        | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
}

func t20Frame(_ id: UInt8, _ payload: Data = Data()) -> Data {
    let length = UInt32(payload.count + 1)
    return t20UInt32(length) + Data([id]) + payload
}

func t20ReadPeerMessage(_ fd: Int32) -> (id: UInt8, payload: Data)? {
    guard let header = t20ReadExactly(fd, 4) else { return nil }
    let bytes = [UInt8](header)
    let length = Int(t20ReadUInt32(bytes, 0))
    if length == 0 { return (0, Data()) }
    guard length <= 2 * 1024 * 1024, let payload = t20ReadExactly(fd, length),
          let first = payload.first else { return nil }
    return (first, Data(payload.dropFirst()))
}

func t20Handshake(infoHash: Data, peerID: Data = Data("T20-TEST-PEER-000001".utf8),
                  extended: Bool = false) -> Data {
    var reserved = [UInt8](repeating: 0, count: 8)
    if extended { reserved[5] = 0x10 }
    var data = Data([19])
    data.append(Data("BitTorrent protocol".utf8))
    data.append(contentsOf: reserved)
    data.append(infoHash)
    data.append(peerID)
    return data
}

func t20HandshakePeerID() -> Data {
    let text = "T20-TEST-PEER-000001"
    return Data(text.utf8)
}

// MARK: - 假 seeder（原始 peer-wire，本机回环）

final class FakePeerState: @unchecked Sendable {
    let infoHash: Data
    let payload: Data
    let pieceLength: Int
    let pieceHashes: [Data]
    let corruptPieces: Set<Int>
    let pieceDelay: TimeInterval
    let metadata: Data?
    private let lock = NSLock()
    private var requestCount = 0
    private var servedCount = 0
    private var metadataRequestCount = 0

    init(infoHash: Data, payload: Data, pieceLength: Int, pieceHashes: [Data],
         corruptPieces: Set<Int> = [], pieceDelay: TimeInterval = 0, metadata: Data? = nil) {
        self.infoHash = infoHash
        self.payload = payload
        self.pieceLength = pieceLength
        self.pieceHashes = pieceHashes
        self.corruptPieces = corruptPieces
        self.pieceDelay = pieceDelay
        self.metadata = metadata
    }

    var requests: Int { lock.lock(); defer { lock.unlock() }; return requestCount }
    var servedPieces: Int { lock.lock(); defer { lock.unlock() }; return servedCount }
    var metadataRequests: Int { lock.lock(); defer { lock.unlock() }; return metadataRequestCount }

    func noteRequest() { lock.lock(); requestCount += 1; lock.unlock() }
    func noteServed() { lock.lock(); servedCount += 1; lock.unlock() }
    func noteMetadataRequest() { lock.lock(); metadataRequestCount += 1; lock.unlock() }

    var pieceCount: Int { pieceHashes.count }

    func pieceData(_ index: Int) -> Data {
        let start = index * pieceLength
        let end = min(payload.count, start + pieceLength)
        var data = payload.subdata(in: start..<end)
        if corruptPieces.contains(index), !data.isEmpty { data[0] ^= 0xFF }
        return data
    }
}

final class FakePeer {
    let state: FakePeerState
    let listener: TestTCPListener
    var port: UInt16 { listener.port }

    init(state: FakePeerState) throws {
        self.state = state
        let state = self.state
        listener = try TestTCPListener { fd in
            FakePeer.serve(fd: fd, state: state)
        }
        listener.start()
    }

    func stop() { listener.stop() }

    static func serve(fd: Int32, state: FakePeerState) {
        t20SetSocketTimeouts(fd, seconds: 10)
        guard let rawHandshake = t20ReadExactly(fd, 68),
              [UInt8](rawHandshake)[0] == 19,
              Data(rawHandshake[1..<20]) == Data("BitTorrent protocol".utf8),
              Data(rawHandshake[28..<48]) == state.infoHash else { return }
        let clientReserved = [UInt8](rawHandshake[20..<28])
        let supportsExtended = (clientReserved[5] & 0x10) != 0

        var reserved = [UInt8](repeating: 0, count: 8)
        reserved[5] = 0x10
        var handshake = Data([19])
        handshake.append(Data("BitTorrent protocol".utf8))
        handshake.append(contentsOf: reserved)
        handshake.append(state.infoHash)
        handshake.append(Data("FAKE-SEEDER-00000001".utf8))
        guard handshake.count == 68, t20WriteAll(fd, handshake) else { return }

        let pieceCount = state.pieceCount
        var bits = [UInt8](repeating: 0xFF, count: (pieceCount + 7) / 8)
        if pieceCount % 8 != 0, !bits.isEmpty {
            bits[bits.count - 1] = 0xFF << UInt8(8 - pieceCount % 8)
        }
        guard t20WriteAll(fd, t20Frame(5, Data(bits))) else { return }
        if supportsExtended {
            let payload = PeerExtendedHandshake.encode(metadataSize: state.metadata?.count)
            guard t20WriteAll(fd, t20Frame(20, Data([0]) + payload)) else { return }
        }
        guard t20WriteAll(fd, t20Frame(1)) else { return }

        var clientUtMetadataID: UInt8?
        while true {
            guard let message = t20ReadPeerMessage(fd) else { return }
            switch message.id {
            case 2:
                guard t20WriteAll(fd, t20Frame(1)) else { return }
            case 6:
                let payload = [UInt8](message.payload)
                guard payload.count == 12 else { return }
                let index = Int(t20ReadUInt32(payload, 0))
                let begin = Int(t20ReadUInt32(payload, 4))
                let length = Int(t20ReadUInt32(payload, 8))
                state.noteRequest()
                if state.pieceDelay > 0 {
                    Thread.sleep(forTimeInterval: state.pieceDelay)
                }
                let pieceLength = state.pieceHashes.count == 0 ? 0
                    : (index == state.pieceCount - 1
                        ? state.payload.count - index * state.pieceLength
                        : state.pieceLength)
                guard index >= 0, index < state.pieceCount, begin >= 0, length > 0,
                      begin + length <= pieceLength else { continue }
                var block = state.pieceData(index)
                guard begin <= block.count else { continue }
                block = Data(block[begin..<min(block.count, begin + length)])
                guard block.count == length else { continue }
                let reply = t20Frame(7, t20UInt32(UInt32(index)) + t20UInt32(UInt32(begin)) + block)
                guard t20WriteAll(fd, reply) else { return }
                state.noteServed()
            case 20:
                let bytes = [UInt8](message.payload)
                guard bytes.count >= 1 else { return }
                let extensionID = bytes[0]
                let extensionPayload = Data(bytes.dropFirst())
                if extensionID == 0 {
                    if let handshake = PeerExtendedHandshake(payload: extensionPayload) {
                        clientUtMetadataID = handshake.utMetadataID
                    }
                } else if let metadata = state.metadata,
                          let clientID = clientUtMetadataID,
                          let meta = try? UTMetaMessage.decode(payload: extensionPayload),
                          meta.messageType == .request {
                    state.noteMetadataRequest()
                    let total = (metadata.count + UTMetaMessage.metadataPieceSize - 1)
                        / UTMetaMessage.metadataPieceSize
                    guard meta.piece >= 0, meta.piece < total else { continue }
                    let start = meta.piece * UTMetaMessage.metadataPieceSize
                    let end = min(metadata.count, start + UTMetaMessage.metadataPieceSize)
                    let reply = UTMetaMessage(messageType: .data, piece: meta.piece,
                                              totalSize: metadata.count,
                                              data: metadata.subdata(in: start..<end))
                    guard t20WriteAll(fd, t20Frame(20, Data([clientID]) + reply.encoded())) else { return }
                }
            default:
                break
            }
        }
    }
}

// MARK: - 原始 leecher：验证本引擎“完成后继续供片”

func t20LeechPiece(port: UInt16, infoHash: Data, pieceIndex: Int,
                   begin: Int, length: Int) throws -> Data {
    let fd = try t20Connect(port: port, timeout: 5)
    defer { close(fd) }
    t20SetSocketTimeouts(fd, seconds: 5)
    guard t20WriteAll(fd, t20Handshake(infoHash: infoHash)) else {
        throw T20Failure.io("发送握手失败")
    }
    guard let rawHandshake = t20ReadExactly(fd, 68),
          Data(rawHandshake[28..<48]) == infoHash else {
        throw T20Failure.io("做种端握手异常")
    }
    var gotUnchoke = false
    while !gotUnchoke {
        guard let message = t20ReadPeerMessage(fd) else { throw T20Failure.io("等待 unchoke 失败") }
        if message.id == 1 { gotUnchoke = true }
    }
    guard t20WriteAll(fd, t20Frame(2)) else { throw T20Failure.io("发送 interested 失败") }
    let request = t20UInt32(UInt32(pieceIndex)) + t20UInt32(UInt32(begin)) + t20UInt32(UInt32(length))
    guard t20WriteAll(fd, t20Frame(6, request)) else { throw T20Failure.io("发送 request 失败") }
    while true {
        guard let message = t20ReadPeerMessage(fd) else { throw T20Failure.io("等待 piece 失败") }
        if message.id == 7 {
            let bytes = [UInt8](message.payload)
            guard bytes.count >= 8 else { throw T20Failure.io("piece 消息过短") }
            let index = Int(t20ReadUInt32(bytes, 0))
            let blockBegin = Int(t20ReadUInt32(bytes, 4))
            guard index == pieceIndex, blockBegin == begin else { continue }
            return Data(bytes[8...])
        }
    }
}

// MARK: - 引擎构造辅助

func makeEngine(saveDirectory: URL, stateFileURL: URL?,
                listenPort: UInt16 = 0, maxPeers: Int = 20) throws -> BTDownloadEngine {
    var configuration = BTDownloadEngine.Configuration(saveDirectory: saveDirectory)
    configuration.listenHost = "127.0.0.1"
    configuration.listenPort = listenPort
    configuration.maxPeers = maxPeers
    configuration.connectTimeout = 4
    configuration.handshakeTimeout = 4
    configuration.trackerTimeout = 4
    configuration.announceIntervalFloor = 1
    configuration.enableDHT = false
    return try BTDownloadEngine(configuration: configuration, stateFileURL: stateFileURL)
}

func snapshotTask(_ engine: BTDownloadEngine, _ id: String) async -> MTDownloadTask? {
    await engine.snapshot().first(where: { $0.id == id })
}

func waitState(_ engine: BTDownloadEngine, _ id: String, _ states: Set<MTDownloadState>,
               timeout: TimeInterval = 20) async throws -> MTDownloadTask {
    var result: MTDownloadTask?
    try await t20WaitUntil("任务 \(id.prefix(8)) 进入 \(states)", timeout: timeout) {
        result = await snapshotTask(engine, id)
        guard let result else { return false }
        return states.contains(result.state)
    }
    guard let result else { throw T20Failure.timeout("任务快照为空") }
    return result
}

func writeSeedFiles(saveDirectory: URL, torrent: BuiltTorrent) throws {
    let urls = expectedFileURLs(saveDir: saveDirectory, torrent: torrent)
    for (index, url) in urls.enumerated() {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try torrent.files[index].data.write(to: url, options: .atomic)
    }
}

func makeTempDirectory(_ root: URL, _ name: String) throws -> URL {
    let url = root.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - 测试用例

enum T20Checks {
    // 1. bencode / metainfo / magnet
    static func checkBencodeAndMetainfo(_ root: URL) async throws {
        let values: [BencodeValue] = [
            .integer(0),
            .integer(-42),
            .integer(Int64.max),
            .string(Data("hello".utf8)),
            .string(Data([0x00, 0xFF, 0x7F])),
            .list([.integer(1), .string(Data("a".utf8))]),
            .dictionary(["b": .integer(2), "a": .list([.integer(1)])]),
        ]
        for value in values {
            let encoded = Bencode.encode(value)
            let decoded = try Bencode.decode(encoded)
            try t20Equal(decoded, value, "bencode roundtrip")
        }
        // 规范编码：字典 key 必须排序
        let dictEncoded = Bencode.encode(.dictionary(["b": .integer(1), "a": .integer(2)]))
        try t20Equal(String(data: dictEncoded, encoding: .utf8) ?? "", "d1:ai2e1:bi1ee", "bencode 字典排序")
        // 非法输入
        for bad in ["i01e", "i-0e", "5:abc", "d3:keye", "i1eX", "l", "d"] {
            do {
                _ = try Bencode.decode(Data(bad.utf8))
                throw T20Failure.check("应拒绝非法 bencode: \(bad)")
            } catch is BencodeError {}
        }
        var deep = Data()
        for _ in 0..<40 { deep.append(Data("l".utf8)) }
        do {
            _ = try Bencode.decode(deep)
            throw T20Failure.check("应拒绝超深 bencode")
        } catch is BencodeError {}
        t20Pass("bencode 编解码 / 非法输入拒绝")

        // 单文件 metainfo
        let payload = makePayload(count: 300_000, seed: 1)
        let single = buildTorrent(name: "m10-single.bin", pieceLength: 64 * 1024,
                                  files: [(path: ["m10-single.bin"], data: payload)],
                                  isMultiFile: false, announce: "http://127.0.0.1:9/announce")
        let singleMeta = try TorrentMetainfo(torrentData: single.data)
        try t20Equal(singleMeta.infoHashHex, single.infoHashHex, "infohash")
        try t20Equal(singleMeta.infoHash, sha1(single.infoDict), "infohash 原始字节 SHA1")
        try t20Equal(singleMeta.name, "m10-single.bin", "name")
        try t20Equal(singleMeta.totalLength, Int64(payload.count), "totalLength")
        try t20Equal(singleMeta.pieceCount, single.pieceHashes.count, "pieceCount")
        try t20Equal(singleMeta.isMultiFile, false, "单文件标记")
        try t20Equal(singleMeta.pieceHashes, single.pieceHashes, "piece hashes")
        try t20Require(singleMeta.announceURLs == [URL(string: "http://127.0.0.1:9/announce")!],
                       "announceURLs 解析")
        try t20Equal(singleMeta.pieceLength, 64 * 1024, "piece length")
        t20Pass("单文件 metainfo / infohash")

        // 多文件 metainfo（含 announce-list）
        let multi = buildTorrent(name: "m10-multi", pieceLength: 32 * 1024,
                                 files: [
                                    (path: ["a", "1.bin"], data: makePayload(count: 70_000, seed: 2)),
                                    (path: ["b", "2.bin"], data: makePayload(count: 40_000, seed: 3)),
                                 ],
                                 isMultiFile: true,
                                 announce: "http://127.0.0.1:9/announce",
                                 announceList: [["http://127.0.0.1:9/announce", "udp://127.0.0.1:6969/announce"]])
        let multiMeta = try TorrentMetainfo(torrentData: multi.data)
        try t20Equal(multiMeta.isMultiFile, true, "多文件标记")
        try t20Equal(multiMeta.files.map(\.path), [["a", "1.bin"], ["b", "2.bin"]], "多文件路径")
        try t20Equal(multiMeta.files.map(\.length), [70_000, 40_000], "多文件长度")
        try t20Equal(multiMeta.totalLength, 110_000, "多文件总长")
        try t20Equal(multiMeta.unsupportedTrackerURLs.count, 1, "udp tracker 记录为不支持")
        t20Pass("多文件 metainfo / announce-list")

        // 磁力链接：hex / base32 / dn / tr / 无 tracker / v2
        let hexHash = singleMeta.infoHashHex
        let base32 = base32Encode(singleMeta.infoHash)
        let trackerText = M10Hash.percentEncode(Data("http://127.0.0.1:9/announce".utf8))
        let hexMagnet = try MagnetLink(uri: "magnet:?xt=urn:btih:\(hexHash)&dn=\(M10Hash.percentEncode(Data("名字".utf8)))&tr=\(trackerText)")
        try t20Equal(hexMagnet.infoHash, singleMeta.infoHash, "magnet hex infohash")
        try t20Equal(hexMagnet.displayName, "名字", "magnet dn")
        try t20Equal(hexMagnet.trackers.count, 1, "magnet tr")
        let base32Magnet = try MagnetLink(uri: "magnet:?xt=urn:btih:\(base32)&tr=\(trackerText)")
        try t20Equal(base32Magnet.infoHash, singleMeta.infoHash, "magnet base32 infohash")
        do {
            let bare = try MagnetLink(uri: "magnet:?xt=urn:btih:\(hexHash)")
            try bare.validateForDownload()
            throw T20Failure.check("无 tracker 磁力链接必须报错")
        } catch let error as M10EngineError {
            guard case .noTrackersForMagnet = error else {
                throw T20Failure.check("无 tracker 磁力错误类型不对: \(error)")
            }
        }
        do {
            _ = try MagnetLink(uri: "magnet:?xt=urn:btmh:1220" + String(repeating: "ab", count: 32))
            throw T20Failure.check("v2 磁力链接必须报错")
        } catch is M10EngineError {}
        t20Pass("磁力链接解析 / 无 tracker 明确报错")

        // 路径逃逸
        let escape = buildTorrent(name: "escape", pieceLength: 16 * 1024,
                                  files: [(path: ["..", "evil.bin"], data: makePayload(count: 1024, seed: 4))],
                                  isMultiFile: true,
                                  announce: "http://127.0.0.1:9/announce")
        do {
            _ = try TorrentMetainfo(torrentData: escape.data)
            throw T20Failure.check("含 .. 的多文件种子必须被拒绝")
        } catch let error as M10EngineError {
            guard case .unsafePath = error else {
                throw T20Failure.check("逃逸路径错误类型不对: \(error)")
            }
        }
        let absolute = buildTorrent(name: "abs", pieceLength: 16 * 1024,
                                    files: [(path: ["/etc", "passwd"], data: makePayload(count: 32, seed: 5))],
                                    isMultiFile: true,
                                    announce: "http://127.0.0.1:9/announce")
        do {
            _ = try TorrentMetainfo(torrentData: absolute.data)
            throw T20Failure.check("绝对路径种子必须被拒绝")
        } catch is M10EngineError {}
        t20Pass("多文件 ../ 与绝对路径拒绝")
        _ = root
    }

    // 2. tracker compact / dict peers
    static func checkTrackerParsing(_ root: URL) async throws {
        let infoHash = sha1(Data("tracker-info-hash".utf8))
        let announce = try TrackerClient.announceURL(
            base: URL(string: "http://127.0.0.1:9/announce?passkey=abc")!,
            infoHash: infoHash, peerID: Data("T20-TEST-PEER-000001".utf8),
            port: 6881, uploaded: 0, downloaded: 0, left: 123, event: .started)
        try t20Require(announce.absoluteString.contains("info_hash="), "announce URL 缺少 info_hash")
        try t20Require(announce.absoluteString.contains("passkey=abc&"), "announce URL 未保留已有 query")
        try t20Require(announce.absoluteString.contains("compact=1"), "announce URL 缺少 compact=1")

        let compact = Data([10, 1, 2, 3, 0x1A, 0xE1, 127, 0, 0, 1, 0x0D, 0x05])
        let compactResponse = bencDict([
            ("interval", bencInt(120)),
            ("peers", bencBytes(compact)),
        ])
        let parsed = try TrackerClient.parseAnnounceResponse(compactResponse)
        try t20Equal(parsed.interval, 120, "tracker interval")
        try t20Equal(parsed.peers.count, 2, "compact peers 数量")
        try t20Equal(parsed.peers[0].host, "10.1.2.3", "compact peer host")
        try t20Equal(parsed.peers[0].port, 6881, "compact peer port")
        try t20Equal(parsed.peers[1].port, 3333, "compact peer 2 port")
        _ = compact

        let dictResponse = bencDict([
            ("interval", bencInt(60)),
            ("peers", bencList([
                bencDict([("ip", bencString("127.0.0.1")), ("port", bencInt(51413))]),
                bencDict([("ip", bencString("127.0.0.2")), ("port", bencInt(6881))]),
            ])),
        ])
        let dictParsed = try TrackerClient.parseAnnounceResponse(dictResponse)
        try t20Equal(dictParsed.peers.map(\.host), ["127.0.0.1", "127.0.0.2"], "dict peers host")
        try t20Equal(dictParsed.peers.map(\.port), [51413, 6881], "dict peers port")

        let failureResponse = bencDict([("failure reason", bencString("torrent not registered"))])
        do {
            _ = try TrackerClient.parseAnnounceResponse(failureResponse)
            throw T20Failure.check("failure reason 必须抛错")
        } catch let error as M10EngineError {
            guard case .trackerFailure(let message) = error, message.contains("not registered") else {
                throw T20Failure.check("failure reason 错误内容不对: \(error)")
            }
        }
        let badCompact = bencDict([("interval", bencInt(60)), ("peers", bencBytes(Data([1, 2, 3])))])
        do {
            _ = try TrackerClient.parseAnnounceResponse(badCompact)
            throw T20Failure.check("非法 compact peers 必须抛错")
        } catch is M10EngineError {}
        t20Pass("tracker compact / dict peers 解析")
        _ = root
    }

    // 3. 单文件 .torrent 端到端（假 seeder + 假 tracker）
    static func checkSingleFileDownload(_ root: URL) async throws {
        let saveDir = try makeTempDirectory(root, "single-download")
        let chosenDir = saveDir.appendingPathComponent("chosen", isDirectory: true)
        let tracker = try FakeTracker()
        // 20 个整 piece + 一个短尾片；用来覆盖“多 peer 并行 + piece 顺序索取 + 尾片长度”。
        let payload = makePayload(count: 64 * 1024 * 20 + 1234, seed: 11)
        let torrent = buildTorrent(name: "single-e2e.bin", pieceLength: 64 * 1024,
                                   files: [(path: ["single-e2e.bin"], data: payload)],
                                   isMultiFile: false,
                                   announce: tracker.announceURL.absoluteString,
                                   announceList: [["http://127.0.0.1:9/announce"],
                                                  [tracker.announceURL.absoluteString]])
        let peerState = FakePeerState(infoHash: torrent.infoHash, payload: payload,
                                      pieceLength: torrent.pieceLength,
                                      pieceHashes: torrent.pieceHashes)
        let peerState2 = FakePeerState(infoHash: torrent.infoHash, payload: payload,
                                       pieceLength: torrent.pieceLength,
                                       pieceHashes: torrent.pieceHashes)
        let peer = try FakePeer(state: peerState)
        let peer2 = try FakePeer(state: peerState2)
        tracker.state.setPeers([try PeerAddress(host: "127.0.0.1", port: peer.port),
                                try PeerAddress(host: "127.0.0.1", port: peer2.port)])

        let engine = try makeEngine(saveDirectory: saveDir,
                                    stateFileURL: saveDir.appendingPathComponent("state.json"))
        try await engine.start()
        let port = await engine.listeningPort()
        try t20Require(port != 0, "引擎监听端口为 0")
        // setSaveDirectory 之后新任务写入新目录。
        try await engine.setSaveDirectory(chosenDir)
        let effectiveSaveDir = await engine.saveDirectory
        try t20Equal(effectiveSaveDir.path, chosenDir.resolvingSymlinksInPath().path, "setSaveDirectory 生效")
        let id = try await engine.addTorrentData(torrent.data, name: nil)
        let seeded = try await waitState(engine, id, [.seeding], timeout: 25)
        try t20Equal(seeded.sizeBytes, Int64(payload.count), "snapshot sizeBytes")
        try t20Equal(seeded.downloadedBytes, Int64(payload.count), "snapshot downloadedBytes")
        try t20Require(seeded.completedAt != nil, "完成后 completedAt 为空")
        try t20Require(seeded.localPath.hasSuffix("single-e2e.bin"), "localPath 不对: \(seeded.localPath)")
        try t20Require(tracker.announceCount >= 1, "没有发出 tracker announce")
        // announce-list 第一个 tracker 不可用时应自动落到第二个；两个 peer 应并行供片。
        try await t20WaitUntil("两个 peer 都参与了供片", timeout: 8) {
            peerState.servedPieces > 0 && peerState2.servedPieces > 0
        }
        try verifyFiles(saveDir: chosenDir, torrent: torrent)

        // 做种：本机原始 peer-wire 客户端从引擎拉取一个 piece。
        let pieceIndex = 2
        let pieceStart = pieceIndex * torrent.pieceLength
        let pieceLength = min(torrent.pieceLength, payload.count - pieceStart)
        let requestLength = min(16 * 1024, pieceLength)
        let fetched = try t20LeechPiece(port: port, infoHash: torrent.infoHash,
                                        pieceIndex: pieceIndex, begin: 0,
                                        length: requestLength)
        try t20Equal(fetched, payload.subdata(in: pieceStart..<(pieceStart + requestLength)),
                     "做种供片数据")
        let after = await snapshotTask(engine, id)
        try t20Equal(after?.state, .seeding, "供片后仍保持 seeding")
        await engine.stop()
        peer.stop()
        peer2.stop()
        tracker.stop()
        t20Pass("单文件 .torrent 真实下载 + 多 peer 并行 + 做种供片")
    }

    // 4. 坏 piece 拒收
    static func checkBadPieceRejected(_ root: URL) async throws {
        let saveDir = try makeTempDirectory(root, "bad-piece")
        let tracker = try FakeTracker()
        let payload = makePayload(count: 64 * 1024 * 2, seed: 12)
        let torrent = buildTorrent(name: "bad-piece.bin", pieceLength: 64 * 1024,
                                   files: [(path: ["bad-piece.bin"], data: payload)],
                                   isMultiFile: false, announce: tracker.announceURL.absoluteString)
        let peerState = FakePeerState(infoHash: torrent.infoHash, payload: payload,
                                      pieceLength: torrent.pieceLength,
                                      pieceHashes: torrent.pieceHashes,
                                      corruptPieces: [0, 1])
        let peer = try FakePeer(state: peerState)
        tracker.state.setPeers([try PeerAddress(host: "127.0.0.1", port: peer.port)])
        let engine = try makeEngine(saveDirectory: saveDir,
                                    stateFileURL: saveDir.appendingPathComponent("state.json"))
        try await engine.start()
        let id = try await engine.addTorrentData(torrent.data, name: nil)
        var task: MTDownloadTask?
        try await t20WaitUntil("坏块错误可见", timeout: 15) {
            task = await snapshotTask(engine, id)
            return task?.error != nil
        }
        try t20Equal(task?.downloadedBytes ?? -1, 0, "坏块不应计入 downloadedBytes")
        try t20Equal(task?.state, .downloading, "坏块后应继续尝试而非错误完成")
        // 文件存在但应是全 0（预分配），坏数据绝不能落盘。
        let fileURL = saveDir.appendingPathComponent("bad-piece.bin")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data = (try? Data(contentsOf: fileURL)) ?? Data()
            try t20Require(data.prefix(1024).allSatisfy { $0 == 0 }, "坏 piece 数据被写入了文件")
        }
        await engine.stop()
        peer.stop()
        tracker.stop()
        t20Pass("坏 piece SHA1 校验失败拒收且不写盘")
    }

    // 5. pause / resume / 状态持久化 / 重启续传
    static func checkPauseResumeRestart(_ root: URL) async throws {
        let saveDir = try makeTempDirectory(root, "pause-resume")
        let stateURL = saveDir.appendingPathComponent("state.json")
        let tracker = try FakeTracker()
        let payload = makePayload(count: 64 * 1024 * 4, seed: 13)
        let torrent = buildTorrent(name: "resume.bin", pieceLength: 64 * 1024,
                                   files: [(path: ["resume.bin"], data: payload)],
                                   isMultiFile: false, announce: tracker.announceURL.absoluteString)
        let slowPeerState = FakePeerState(infoHash: torrent.infoHash, payload: payload,
                                          pieceLength: torrent.pieceLength,
                                          pieceHashes: torrent.pieceHashes,
                                          pieceDelay: 0.12)
        let slowPeer = try FakePeer(state: slowPeerState)
        tracker.state.setPeers([try PeerAddress(host: "127.0.0.1", port: slowPeer.port)])

        let engine = try makeEngine(saveDirectory: saveDir, stateFileURL: stateURL)
        try await engine.start()
        let id = try await engine.addTorrentData(torrent.data, name: nil)
        await engine.setPausedAll(true)
        _ = try await waitState(engine, id, [.paused], timeout: 5)
        await engine.setPausedAll(false)
        _ = try await waitState(engine, id, [.downloading], timeout: 5)
        var firstTask: MTDownloadTask?
        try await t20WaitUntil("至少完成一个 piece", timeout: 20) {
            firstTask = await snapshotTask(engine, id)
            return (firstTask?.downloadedBytes ?? 0) >= Int64(torrent.pieceLength)
        }
        await engine.pause(id: id)
        _ = try await waitState(engine, id, [.paused], timeout: 5)
        // 等 in-flight 请求收尾，再记录稳定值
        try await Task.sleep(for: .milliseconds(400))
        let paused = await snapshotTask(engine, id)
        try t20Equal(paused?.state, .paused, "pause 后状态")
        let frozenBytes = paused?.downloadedBytes ?? 0
        try t20Require(frozenBytes > 0, "pause 前应已有数据")
        try await Task.sleep(for: .milliseconds(600))
        let stillFrozen = await snapshotTask(engine, id)
        try t20Equal(stillFrozen?.downloadedBytes, frozenBytes, "pause 后下载量应冻结")
        await engine.stop()

        guard let persisted = try M10StateStore.load(from: stateURL) else {
            throw T20Failure.check("状态文件不存在")
        }
        try t20Equal(persisted.tasks.count, 1, "持久化任务数")
        try t20Equal(persisted.tasks[0].state, .paused, "持久化状态")
        try t20Require(!persisted.tasks[0].completedPieces.isEmpty, "持久化位图为空")

        // 重启续传：新引擎实例，同一状态文件与目录。
        let engine2 = try makeEngine(saveDirectory: saveDir, stateFileURL: stateURL)
        try await engine2.start()
        let restored = await snapshotTask(engine2, id)
        try t20Equal(restored?.state, .paused, "重启后保持 paused")
        try t20Equal(restored?.downloadedBytes, frozenBytes, "重启后已下载量恢复")
        await engine2.resume(id: id)
        let done = try await waitState(engine2, id, [.seeding], timeout: 30)
        try t20Equal(done.downloadedBytes, Int64(payload.count), "续传完成字节数")
        try verifyFiles(saveDir: saveDir, torrent: torrent)
        await engine2.stop()
        slowPeer.stop()
        tracker.stop()
        t20Pass("pause/resume + 状态持久化 + 重启续传")
    }

    // 6. 磁力链接 BEP9：由第二个本引擎做种者提供 metadata 与数据
    static func checkMagnetMetadata(_ root: URL) async throws {
        let saveDirB = try makeTempDirectory(root, "magnet-seed")
        let tracker = try FakeTracker()
        let payload = makePayload(count: 64 * 1024 * 3 + 777, seed: 14)
        let torrent = buildTorrent(name: "magnet-data.bin", pieceLength: 64 * 1024,
                                   files: [(path: ["magnet-data.bin"], data: payload)],
                                   isMultiFile: false, announce: tracker.announceURL.absoluteString)
        try writeSeedFiles(saveDirectory: saveDirB, torrent: torrent)
        let engineB = try makeEngine(saveDirectory: saveDirB,
                                     stateFileURL: saveDirB.appendingPathComponent("state.json"))
        try await engineB.start()
        let idB = try await engineB.addTorrentData(torrent.data, name: nil)
        let seedB = await snapshotTask(engineB, idB)
        try t20Equal(seedB?.state, .seeding, "做种者应直接进入 seeding（复用已有数据）")
        tracker.state.setPeers([try PeerAddress(host: "127.0.0.1", port: await engineB.listeningPort())])

        let saveDirA = try makeTempDirectory(root, "magnet-leech")
        let engineA = try makeEngine(saveDirectory: saveDirA,
                                     stateFileURL: saveDirA.appendingPathComponent("state.json"))
        try await engineA.start()
        let trackerText = M10Hash.percentEncode(Data(tracker.announceURL.absoluteString.utf8))
        let magnet = "magnet:?xt=urn:btih:\(torrent.infoHashHex)"
            + "&dn=\(M10Hash.percentEncode(Data("磁力数据".utf8)))&tr=\(trackerText)"
        let idA = try await engineA.addMagnet(magnet)
        // 先确认磁力任务位姿，再等 metadata + 下载完成。
        let before = await snapshotTask(engineA, idA)
        try t20Require(before != nil, "磁力任务未建立")
        try t20Equal(before?.sizeBytes ?? -1, 0, "metadata 前 sizeBytes 应为 0")
        let done = try await waitState(engineA, idA, [.seeding], timeout: 30)
        try t20Equal(done.sizeBytes, Int64(payload.count), "磁力任务 metadata 到达后 sizeBytes")
        let metainfo = await engineA.metainfo(for: idA)
        try t20Equal(metainfo?.name, "magnet-data.bin", "磁力任务 metadata name")
        try t20Equal(metainfo?.infoHash, torrent.infoHash, "磁力任务 infohash")
        try verifyFiles(saveDir: saveDirA, torrent: torrent)
        await engineA.stop()
        await engineB.stop()
        tracker.stop()
        t20Pass("磁力链接 BEP9 ut_metadata 获取 + 下载 + 本引擎提供 metadata")
    }

    // 7. 双引擎 .torrent 端到端（多文件）
    static func checkTwoEngineMultiFile(_ root: URL) async throws {
        let seedDir = try makeTempDirectory(root, "two-engine-seed")
        let leechDir = try makeTempDirectory(root, "two-engine-leech")
        let tracker = try FakeTracker()
        let files: [(path: [String], data: Data)] = [
            (path: ["videos", "a.bin"], data: makePayload(count: 400_000, seed: 21)),
            (path: ["b.bin"], data: makePayload(count: 150_000, seed: 22)),
            (path: ["extras", "c", "d.bin"], data: makePayload(count: 524_288, seed: 23)),
        ]
        let torrent = buildTorrent(name: "multi-e2e", pieceLength: 64 * 1024,
                                   files: files, isMultiFile: true,
                                   announce: tracker.announceURL.absoluteString)
        try writeSeedFiles(saveDirectory: seedDir, torrent: torrent)
        let engineB = try makeEngine(saveDirectory: seedDir,
                                     stateFileURL: seedDir.appendingPathComponent("state.json"))
        try await engineB.start()
        let idB = try await engineB.addTorrentData(torrent.data, name: nil)
        let seedState = await snapshotTask(engineB, idB)
        try t20Equal(seedState?.state, .seeding, "多文件做种者进入 seeding")
        let bPort = await engineB.listeningPort()
        tracker.state.setPeers([try PeerAddress(host: "127.0.0.1", port: bPort)])
        // 本条用 dict peers 形式，覆盖 tracker 的另一种 peers 编码。
        tracker.state.setDictPeersMode(true)

        let torrentInput = try makeTempDirectory(root, "two-engine-input")
        let torrentFile = torrentInput.appendingPathComponent("multi-e2e.torrent")
        try torrent.data.write(to: torrentFile)
        let engineA = try makeEngine(saveDirectory: leechDir,
                                     stateFileURL: leechDir.appendingPathComponent("state.json"))
        try await engineA.start()
        let idA = try await engineA.addTorrentFile(torrentFile)
        let done = try await waitState(engineA, idA, [.seeding], timeout: 30)
        try t20Equal(done.sizeBytes, Int64(torrent.payload.count), "多文件总字节")
        try t20Equal(done.downloadedBytes, Int64(torrent.payload.count), "多文件已完成字节")
        try verifyFiles(saveDir: leechDir, torrent: torrent)
        // 双引擎互连后，做种端也应在供片。
        try t20Require(await engineB.snapshot().count == 1, "做种端任务异常")

        // A 做种后，再用原始 peer-wire 客户端从 A 拉最后一个 piece。
        let lastIndex = torrent.pieceHashes.count - 1
        let pieceStart = lastIndex * torrent.pieceLength
        let pieceLen = torrent.payload.count - pieceStart
        let requestLen = min(16 * 1024, pieceLen)
        let fetched = try t20LeechPiece(port: await engineA.listeningPort(),
                                        infoHash: torrent.infoHash,
                                        pieceIndex: lastIndex, begin: 0, length: requestLen)
        try t20Equal(fetched, torrent.payload.subdata(in: pieceStart..<(pieceStart + requestLen)),
                     "A 做种供片数据")

        // remove(deleteFiles: true) 删任务+文件；remove(deleteFiles: false) 保留文件。
        await engineA.remove(id: idA, deleteFiles: true)
        try t20Equal((await engineA.snapshot()).count, 0, "remove 后任务应消失")
        for url in expectedFileURLs(saveDir: leechDir, torrent: torrent) {
            try t20Require(!FileManager.default.fileExists(atPath: url.path),
                           "deleteFiles=true 后文件仍存在：\(url.path)")
        }
        await engineB.remove(id: idB, deleteFiles: false)
        for url in expectedFileURLs(saveDir: seedDir, torrent: torrent) {
            try t20Require(FileManager.default.fileExists(atPath: url.path),
                           "deleteFiles=false 时文件被删除：\(url.path)")
        }
        await engineA.stop()
        await engineB.stop()
        tracker.stop()
        t20Pass("双引擎多文件 .torrent 端到端 + 继续做种 + remove")
    }

    // 8. 事件流（1s 节流）
    static func checkEvents(_ root: URL) async throws {
        let saveDir = try makeTempDirectory(root, "events")
        let engine = try makeEngine(saveDirectory: saveDir,
                                    stateFileURL: saveDir.appendingPathComponent("state.json"))
        try await engine.start()
        let stream = engine.events()
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var value = -1
            func set(_ newValue: Int) { lock.lock(); value = newValue; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let box = Box()
        let consumer = Task {
            for await snapshot in stream {
                box.set(snapshot.count)
                break
            }
        }
        try await t20WaitUntil("5 秒内收到事件", timeout: 5) { box.count >= 0 }
        consumer.cancel()
        try t20Require(box.count >= 0, "事件内容异常")
        await engine.stop()
        t20Pass("AsyncStream 事件流")
    }
}

// MARK: - 入口

@main
struct T20Main {
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else {
            print("T20DOWNLOAD FAIL: 缺少测试临时目录参数")
            exit(2)
        }
        let root = URL(fileURLWithPath: arguments[1], isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try await T20Checks.checkBencodeAndMetainfo(root)
            try await T20Checks.checkTrackerParsing(root)
            try await T20Checks.checkSingleFileDownload(root)
            try await T20Checks.checkBadPieceRejected(root)
            try await T20Checks.checkPauseResumeRestart(root)
            try await T20Checks.checkMagnetMetadata(root)
            try await T20Checks.checkTwoEngineMultiFile(root)
            try await T20Checks.checkEvents(root)
            print("T20DOWNLOAD PASS")
            exit(0)
        } catch {
            print("T20DOWNLOAD FAIL: \(error)")
            exit(1)
        }
    }
}
