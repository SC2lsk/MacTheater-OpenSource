// SPDX-License-Identifier: GPL-3.0-or-later
// M00 · One subscription/one connection. M13 owns re-subscription and re-confirmation.
import ContractKit
import Foundation
import Network

enum NasEventFeed {
    static func subscribe(port: UInt16 = 47802, handshakeTimeout: TimeInterval = 5,
                          heartbeatTimeout: TimeInterval = 40) async throws -> AsyncThrowingStream<MTEvent, Error> {
        guard port > 0, handshakeTimeout.isFinite, handshakeTimeout > 0, handshakeTimeout <= 300,
              heartbeatTimeout.isFinite, heartbeatTimeout > 0, heartbeatTimeout <= 300 else { throw URLError(.badURL) }
        let feed = Connection(port: port, handshake: handshakeTimeout, idle: heartbeatTimeout)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { feed.begin($0) }
        } onCancel: { feed.cancel() }
    }
}

// One fixed IPv4 TCP peer; no proxies, redirects, credentials or HTTP body sniffing.
// The official CoreKit server uses close-delimited HTTP/1.x, not chunked transfer coding.
private final class Connection: @unchecked Sendable {
    typealias Stream = AsyncThrowingStream<MTEvent, Error>
    typealias Ready = CheckedContinuation<Stream, Error>
    let port: UInt16, handshake: TimeInterval, idle: TimeInterval
    private let queue = DispatchQueue(label: "mt.m00.nas-feed")
    private var connection: NWConnection?, timer: DispatchSourceTimer?, ready: Ready?, sink: Stream.Continuation?
    private var finished = false, heartbeat = false, frameBytes = 0
    private var line = Data(), frame = Data(), header = Data()
    init(port: UInt16, handshake: TimeInterval, idle: TimeInterval) {
        self.port = port; self.handshake = handshake; self.idle = idle
    }
    func begin(_ waiter: Ready) {
        queue.async { [self] in
            guard !finished else { waiter.resume(throwing: CancellationError()); return }
            ready = waiter
            let transport = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            connection = transport
            // The handler retains its owner until end() clears it, including the no-body handshake interval.
            transport.stateUpdateHandler = { [self] state in
                guard !self.finished else { return }
                switch state {
                case .ready:
                    let request = "GET /v1/events HTTP/1.1\r\nHost: 127.0.0.1:\(self.port)\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n"
                    self.connection?.send(content: Data(request.utf8), completion: .contentProcessed { [weak self] error in
                        guard let self else { return }
                        if let error { self.end(error) } else { self.receive() }
                    })
                case .failed(let error), .waiting(let error): self.end(error)
                case .cancelled: self.end(CancellationError())
                default: break
                }
            }
            let clock = DispatchSource.makeTimerSource(queue: queue); timer = clock
            clock.setEventHandler { [weak self] in self?.end(URLError(.timedOut)) }
            clock.schedule(deadline: .now() + handshake); clock.resume()
            transport.start(queue: queue)
        }
    }
    func cancel() { queue.async { [self] in end(CancellationError()) } }
    private func end(_ error: Error) {
        guard !finished else { return }; finished = true
        timer?.cancel(); timer = nil; connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
        ready?.resume(throwing: error); ready = nil; sink?.finish(throwing: error); sink = nil
    }
    private func receive() {
        guard !finished else { return }
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, eof, error in
            guard let self, !self.finished else { return }
            if let data { self.consume(data) }
            if let error { self.end(error) }
            else if eof { self.end(URLError(.networkConnectionLost)) }
            else { self.receive() }
        }
    }
    private func consume(_ data: Data) {
        guard let waiter = ready else { parseFrames(data); return }
        header.append(data)
        let separator = Data([13,10,13,10])
        guard let split = header.range(of: separator) else {
            if header.count > 16384 { end(URLError(.dataLengthExceedsMaximum)) }; return
        }
        guard split.lowerBound <= 16384,
              let text = String(data: header[..<split.lowerBound], encoding: .ascii) else { end(URLError(.badServerResponse)); return }
        let rows = text.components(separatedBy: "\r\n")
        let status = rows[0].split(separator: " ")
        guard status.count >= 2, ["HTTP/1.0","HTTP/1.1"].contains(status[0]), status[1] == "200" else { end(URLError(.badServerResponse)); return }
        var mime: String?
        for row in rows.dropFirst() {
            guard let colon = row.firstIndex(of: ":") else { end(URLError(.badServerResponse)); return }
            let key = row[..<colon].lowercased(); let value = row[row.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
            if key == "content-type" {
                guard mime == nil else { end(URLError(.badServerResponse)); return }
                mime = value.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
            }
            if ["transfer-encoding","content-length"].contains(key) || (key == "content-encoding" && value != "identity") { end(URLError(.badServerResponse)); return }
        }
        guard mime == "text/event-stream" else { end(URLError(.badServerResponse)); return }
        let body = Data(header[split.upperBound...]); header = Data()
        let (stream, continuation) = Stream.makeStream(bufferingPolicy: .bufferingOldest(32))
        continuation.onTermination = { [weak self] _ in self?.cancel() }
        sink = continuation; ready = nil; timer?.schedule(deadline: .now() + idle)
        waiter.resume(returning: stream); parseFrames(body)
    }
    private func parseFrames(_ data: Data) {
        guard !finished, let sink else { return }
        for byte in data {
            frameBytes += 1
            guard frameBytes <= 65536 + 128 else { end(URLError(.dataLengthExceedsMaximum)); return }
            if byte != 10 { line.append(byte); continue }
            if line.last == 13 { line.removeLast() }
            if line.isEmpty {
                if !frame.isEmpty {
                    guard let event = try? MTJSONCoding.decoder().decode(MTEvent.self, from: frame) else { end(URLError(.cannotParseResponse)); return }
                    guard case .enqueued = sink.yield(event) else { end(URLError(.cannotLoadFromNetwork)); return }
                }
                // Neither trickled bytes nor blank blocks can keep an untrusted feed alive.
                if heartbeat || !frame.isEmpty { timer?.schedule(deadline: .now() + idle) }
                heartbeat = false; frameBytes = 0; frame.removeAll(keepingCapacity: true)
            } else if line.starts(with: "data:".utf8) {
                var bytes = line.dropFirst(5); if bytes.first == 32 { bytes = bytes.dropFirst() }
                if !frame.isEmpty { frame.append(10) }; frame.append(contentsOf: bytes)
            } else if line == Data(": heartbeat".utf8) { heartbeat = true }
            line.removeAll(keepingCapacity: true)
        }
    }
}
