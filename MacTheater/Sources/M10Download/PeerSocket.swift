// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: PeerSocket.swift · 责任: Network.framework TCP 连接封装（就绪等待 / 分块接收 / 发送 / 关闭）
//
// 单条连接只允许一个接收消费者（PeerWireReader）；发送可并发，Order 由 NWConnection 保证。

import Foundation
import Network

final class PeerSocket: @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var closed = false
    private var readerStarted = false
    private var receiveContinuation: AsyncThrowingStream<Data, Error>.Continuation?

    init(connection: NWConnection) {
        self.connection = connection
        self.queue = DispatchQueue(label: "org.mactheater.m10.peer.\(UUID().uuidString.prefix(8))")
    }

    /// 主动连接一个 peer。loopback 测试也走这条路径。
    static func connect(to address: PeerAddress, timeout: TimeInterval = M10Protocol.connectTimeout) async throws -> PeerSocket {
        guard let port = NWEndpoint.Port(rawValue: address.port) else {
            throw M10EngineError.networkFailure("非法端口 \(address.port)")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 10
        tcp.connectionTimeout = Int(max(1, timeout))
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: parameters)
        let socket = PeerSocket(connection: connection)
        try await socket.startAndWaitReady(timeout: timeout)
        return socket
    }

    func startAndWaitReady(timeout: TimeInterval = M10Protocol.connectTimeout) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = ReadyGate(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.succeed()
                case .failed(let error):
                    gate.fail(M10EngineError.networkFailure("peer 连接失败：\(error.localizedDescription)"))
                case .cancelled:
                    gate.fail(M10EngineError.networkFailure("peer 连接已取消"))
                case .waiting(let error):
                    // 回环/局域网首次连接可能短暂 waiting；交给超时兜底。
                    _ = error
                case .setup, .preparing:
                    break
                @unknown default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, !gate.isFinished else { return }
                gate.fail(M10EngineError.timedOut("连接 peer \(self.connection.endpoint) 超时"))
                self.close()
            }
        }
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    var endpointDescription: String {
        switch connection.endpoint {
        case .hostPort(let host, let port): return "\(host):\(port)"
        default: return String(describing: connection.endpoint)
        }
    }

    /// 建立接收流。只能调用一次；消费者结束（取消）会关闭连接。
    func chunks() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.finish()
                return
            }
            receiveContinuation = continuation
            let alreadyStarted = readerStarted
            readerStarted = true
            lock.unlock()
            continuation.onTermination = { [weak self] _ in self?.close() }
            if !alreadyStarted { pump() }
        }
    }

    private func pump() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.lock.lock()
            let continuation = self.receiveContinuation
            let wasClosed = self.closed
            self.lock.unlock()
            if let data, !data.isEmpty { continuation?.yield(data) }
            if let error {
                continuation?.finish(throwing: M10EngineError.networkFailure("peer 接收失败：\(error.localizedDescription)"))
                self.close()
                return
            }
            if isComplete {
                continuation?.finish()
                self.close()
                return
            }
            guard !wasClosed else { return }
            self.queue.async { [weak self] in self?.pump() }
        }
    }

    func send(_ data: Data) async throws {
        if isClosed { throw M10EngineError.networkFailure("peer 连接已关闭") }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: M10EngineError.networkFailure("peer 发送失败：\(error.localizedDescription)"))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        let continuation = receiveContinuation
        receiveContinuation = nil
        lock.unlock()
        guard !wasClosed else { return }
        continuation?.finish()
        connection.cancel()
    }
}

/// 一次性续体闸门：就绪/失败/超时竞争时保证只恢复一次。
final class ReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return continuation == nil
    }

    func succeed() { finish(.success(())) }
    func fail(_ error: Error) { finish(.failure(error)) }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        guard let continuation else { return }
        switch result {
        case .success: continuation.resume()
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}

// MARK: - 消息读取器

final class PeerWireReader: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<Data, Error>.Iterator
    private var buffer = Data()
    private let maxMessageLength: Int

    init(stream: AsyncThrowingStream<Data, Error>,
         maxMessageLength: Int = M10Protocol.maxMessageSize) {
        self.iterator = stream.makeAsyncIterator()
        self.maxMessageLength = maxMessageLength
    }

    var bufferedBytes: Int { buffer.count }

    func readHandshake() async throws -> PeerHandshake {
        let data = try await readExactly(PeerHandshake.length)
        return try PeerHandshake.decode(data)
    }

    func readMessage() async throws -> PeerMessage {
        let header = try await readExactly(4)
        let bytes = [UInt8](header)
        let length = Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
        if length == 0 { return .keepAlive }
        guard length > 0, length <= maxMessageLength else {
            throw M10EngineError.protocolViolation("peer 消息长度非法：\(length)")
        }
        let payload = try await readExactly(length)
        return try PeerWireCodec.decode(payload)
    }

    func readExactly(_ count: Int) async throws -> Data {
        guard count >= 0, count <= maxMessageLength + 4 else {
            throw M10EngineError.protocolViolation("读取长度非法：\(count)")
        }
        try await fill(count)
        let result = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return result
    }

    private func fill(_ count: Int) async throws {
        while buffer.count < count {
            guard let chunk = try await iterator.next() else {
                if buffer.isEmpty { throw M10EngineError.networkFailure("peer 连接已关闭") }
                throw M10EngineError.protocolViolation("peer 在消息中途断开")
            }
            buffer.append(chunk)
            if buffer.count > maxMessageLength + 1024 * 1024 {
                throw M10EngineError.protocolViolation("peer 发送缓冲超限")
            }
        }
    }
}
