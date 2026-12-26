// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: CoreKit · 文件: HTTP.swift · 责任: 最小 HTTP 服务端 / 路由 / SSE

import ContractKit
import CryptoKit
import Foundation
import Network

/// 支持的 HTTP/1.1 方法。
public enum HTTPMethod: String, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
}

/// 不可变请求；头名统一为小写，body 最多 1 MiB。
public struct HTTPRequest: Sendable {
    public let method: HTTPMethod
    public let path: String
    public let query: [String: String]
    public let headers: [String: String]
    public let body: Data
    public let traceId: String

    /// 按契约解码请求体；无效 JSON 或类型不匹配时抛 MT-00-004。
    public func decode<T: Decodable & Sendable>(_ type: T.Type) throws -> T {
        do { return try MTJSONCoding.decoder().decode(type, from: body) } catch {
            throw MTError(code: .badRequest, message: "请求正文不是预期的 JSON")
        }
    }

    /// 按名称取路径或查询参数；路径参数优先，不存在返回 nil。
    public func param(_ name: String) -> String? { query[name] }
}

/// 已编码的 HTTP 响应，可安全跨任务传递。
public struct HTTPResponse: Sendable {
    public let status: Int
    public let body: Data
    public let contentType: String

    /// 编码成功包络；传入 MTError 时编码失败包络。编码错误返回 500。
    public static func json<T: Codable & Sendable>(_ value: T, status: Int = 200) -> HTTPResponse {
        let trace = MTLog.traceId
        let envelope =
            (value as? MTError).map { MTEnvelope<T>.failure($0, traceId: trace) }
            ?? .success(value, traceId: trace)
        do {
            return HTTPResponse(
                status: status, body: try MTJSONCoding.encoder().encode(envelope),
                contentType: "application/json; charset=utf-8")
        } catch {
            // 仅用基础类型编码，避免重入调用方自定义的 Encodable。
            let fallback = MTEnvelope<String>.failure(
                .init(code: .internalError, message: "响应编码失败"), traceId: trace)
            return HTTPResponse(
                status: 500, body: (try? MTJSONCoding.encoder().encode(fallback)) ?? Data(),
                contentType: "application/json; charset=utf-8")
        }
    }

    /// 返回无正文的响应，默认状态码为 204。
    public static func empty(status: Int = 204) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(), contentType: "application/octet-stream")
    }
}

/// 异步路由；请求体有界，处理任务超时时将被取消。
public typealias HTTPHandler = @Sendable (HTTPRequest) async -> HTTPResponse

/// 监听范围。当前阶段只允许显式绑定 IPv4 回环。
public enum Binding: Sendable { case loopback, anyInterface }

/// SSE 输出；每条连接最多有一帧在途。连接关闭后发送为空操作。
public protocol SSEWriter: Sendable {
    /// 紧凑编码 `data: <json>\n\n`；超过 64 KiB 的事件丢弃。短时背压按序缓冲，队列溢出则关闭连接。
    func send(_ event: MTEvent)
    /// 幂等关闭此连接。
    func close()
}

private struct Route: Sendable {
    let method: HTTPMethod
    let parts: [Substring]
    let handlerTimeout: Duration?
    let handler: HTTPHandler

    func parameters(_ path: String) -> [String: String]? {
        let actual = path.split(separator: "/", omittingEmptySubsequences: false)
        guard actual.count == parts.count else { return nil }
        var result: [String: String] = [:]
        for (pattern, component) in zip(parts, actual) {
            if pattern.hasPrefix("{"), pattern.hasSuffix("}"), pattern.count > 2 {
                result[String(pattern.dropFirst().dropLast())] = String(component)
            } else if pattern != component {
                return nil
            }
        }
        return result
    }
}

/// 连接及定时器仅在服务的串行网络队列上使用；写入口另外用锁限制在途帧。
private final class Peer: @unchecked Sendable {
    let connection: NWConnection
    var buffer = Data()
    var timer: DispatchSourceTimer?
    var requestDeadline = ContinuousClock.now.advanced(by: .seconds(2))

    /// Timers run on the network queue. Convert only the remaining budget, never restart it.
    func scheduleDeadline() {
        let remaining = max(Duration.zero, ContinuousClock.now.duration(to: requestDeadline)).components
        let nanos = Int(remaining.seconds) * 1_000_000_000 + Int((remaining.attoseconds + 999_999_999) / 1_000_000_000)
        timer?.schedule(deadline: .now() + .nanoseconds(nanos))
    }
    var task: Task<Void, Never>?
    var writer: EventWriter?
    var responding = false
    var head: RequestHead?
    var trace = MTLog.traceId

    init(_ connection: NWConnection) { self.connection = connection }

    func cancel() {
        timer?.cancel()
        timer = nil
        task?.cancel()
        task = nil
        writer = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

final class EventWriter: SSEWriter, @unchecked Sendable {
    typealias Completion = @Sendable (Bool) -> Void
    typealias Submit = @Sendable (Data, @escaping Completion) -> Void
    private let submit: Submit
    private let disconnect: @Sendable () -> Void
    private let lock = NSLock()
    // One transport send at a time. Bound queued frames *and* bytes per peer, irrespective of publisher count.
    static let maxWaitingFrames = 8, maxWaitingBytes = 128 * 1024
    private var pending = false, closed = false
    private var waiting: [Data] = [], waitingBytes = 0

    convenience init(_ connection: NWConnection) {
        self.init(submit: { frame, done in connection.send(content: frame, completion: .contentProcessed { done($0 == nil) }) }, disconnect: { connection.cancel() })
    }

    init(submit: @escaping Submit, disconnect: @escaping @Sendable () -> Void) {
        self.submit = submit; self.disconnect = disconnect
    }

    func send(_ event: MTEvent) {
        guard let bytes = try? MTJSONCoding.encoder().encode(event), bytes.count <= 65_536 else {
            return
        }
        var frame = Data("data: ".utf8)
        frame.append(bytes)
        frame.append(contentsOf: "\n\n".utf8)
        sendFrame(frame)
    }

    func sendFrame(_ data: Data) {
        enum Action { case send, close, none }
        let action: Action = lock.withLock {
            guard !closed else { return .none }
            guard pending else { pending = true; return .send }
            guard waiting.count < Self.maxWaitingFrames, data.count <= Self.maxWaitingBytes - waitingBytes else {
                closed = true; waiting.removeAll(); waitingBytes = 0; return .close
            }
            waiting.append(data); waitingBytes += data.count; return .none
        }
        switch action { case .send: flush(data); case .close: disconnect(); case .none: break }
    }

    private func flush(_ bytes: Data) {
        submit(bytes) { [weak self] ok in
            guard let self else { return }
            guard ok else { close(); return }
            let next: Data? = lock.withLock {
                guard !closed, !waiting.isEmpty else { pending = false; return nil }
                let frame = waiting.removeFirst(); waitingBytes -= frame.count; return frame
            }
            if let next { flush(next) }
        }
    }

    func close() {
        let shouldClose = lock.withLock {
            guard !closed else { return false }
            closed = true; waiting.removeAll(); waitingBytes = 0; return true
        }
        if shouldClose { disconnect() }
    }
}

private struct RequestHead {
    let method: HTTPMethod
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let length: Int

    init?(_ bytes: Data) {
        guard let text = String(data: bytes, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let line = lines.first else { return nil }
        let fields = line.split(separator: " ")
        guard fields.count == 3, fields[2] == "HTTP/1.1",
            let method = HTTPMethod(rawValue: String(fields[0])),
            fields[1].hasPrefix("/"), !fields[1].hasPrefix("//"),
            let url = URLComponents(string: String(fields[1])), url.fragment == nil
        else { return nil }
        self.method = method
        path = url.path
        var query: [String: String] = [:]
        for item in url.queryItems ?? [] { query[item.name] = item.value ?? "" }
        self.query = query
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let key = line[..<colon].lowercased()
            guard !key.isEmpty,
                key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                headers[key] == nil
            else { return nil }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else { return nil }
        let rawLength = headers["content-length"] ?? "0"
        guard rawLength.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(rawLength) else {
            return nil
        }
        self.headers = headers
        self.length = length
    }
}

/// 单服务单库：串行仲裁同键操作。磁盘只在带键 POST 上访问，不阻塞网络队列。
private actor ReplayStore {
    struct Entry: Sendable {
        let fingerprint: String
        let expiry: Double
        let trace: String
        let response: HTTPResponse
    }
    private let url: URL
    private let now: @Sendable () -> Date
    private var db: SQLiteStore?
    private var recent = [String: Entry]()
    private struct Flight {
        let fingerprint: String
        let deadline: ContinuousClock.Instant
        let task: Task<Entry, Error>
    }
    private var flights = [String: Flight]()
    private var closed = false
    init(url: URL, now: @escaping @Sendable () -> Date) { self.url = url; self.now = now }

    private func database() throws -> SQLiteStore {
        guard !closed else { throw CancellationError() }
        if let db { return db }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = try SQLiteStore(url: url)
        do {
            try store.execute("""
                CREATE TABLE IF NOT EXISTS replay (
                    id TEXT PRIMARY KEY, fp TEXT NOT NULL, expiry REAL NOT NULL, trace TEXT NOT NULL,
                    status INTEGER NOT NULL, mime TEXT NOT NULL, body BLOB NOT NULL)
                """)
            try store.execute("CREATE INDEX IF NOT EXISTS replay_expiry ON replay(expiry)")
        } catch { store.close(); throw error }
        db = store
        return store
    }

    static func fingerprint(_ request: HTTPRequest) throws -> String {
        let metadata = try JSONSerialization.data(withJSONObject: [request.path, request.query], options: .sortedKeys)
        var hash = SHA256(); hash.update(data: metadata); hash.update(data: request.body)
        return Data(hash.finalize()).base64EncodedString()
    }

    private enum RequestConflict: Error { case mismatchedFingerprint }
    static func isConflict(_ error: Error) -> Bool { error is RequestConflict }

    private func validate(_ actual: String, _ expected: String) throws {
        guard actual == expected else { throw RequestConflict.mismatchedFingerprint }
    }

    func run(key: String, request: HTTPRequest, handler: @escaping HTTPHandler,
             deadline: ContinuousClock.Instant,
             join: @Sendable (ContinuousClock.Instant) -> Void) async throws -> Entry {
        let fp = try Self.fingerprint(request)
        if let flight = flights[key] {
            try validate(flight.fingerprint, fp)
            // A duplicate never extends the first peer's absolute handler budget, even
            // when the business handler is still unwinding a non-cancellable system call.
            join(flight.deadline)
            guard ContinuousClock.now < flight.deadline else { throw CancellationError() }
            return try await flight.task.value
        }
        let timestamp = now().timeIntervalSince1970
        if let hit = recent[key], hit.expiry > timestamp {
            try validate(hit.fingerprint, fp); return hit
        }
        let db = try database()
        try Task.checkCancellation()
        try db.execute("DELETE FROM replay WHERE expiry <= ?", [.real(timestamp)])
        var saved: Entry?
        try db.query("SELECT fp,expiry,trace,status,mime,body FROM replay WHERE id=?", [.text(key)]) { row in
            guard let stored = row.text("fp"), let expires = row.real("expiry"),
                  let trace = row.text("trace"), let status = row.int("status"),
                  let mime = row.text("mime"), let body = row.blob("body") else {
                throw MTError(code: .internalError, message: "无效的幂等记录")
            }
            saved = Entry(fingerprint: stored, expiry: expires, trace: trace,
                          response: HTTPResponse(status: Int(status), body: body, contentType: mime))
        }
        if let saved { try validate(saved.fingerprint, fp); remember(saved, key); return saved }
        if ContinuousClock.now >= deadline { throw CancellationError() }
        // 在第一次挂起前登记任务。单个请求断线不能取消其他请求共同等待的操作。
        guard flights.count < 256 else { throw MTError(code: .rateLimited, message: "在途幂等请求已满") }
        let task = Task { () throws -> Entry in
            defer { flights.removeValue(forKey: key) }
            let operation = Task {
                let result = await MTLog.$requestTraceId.withValue(request.traceId) { await handler(request) }
                try Task.checkCancellation()
                return result
            }
            let watchdog = Task {
                try await ContinuousClock().sleep(until: deadline)
                operation.cancel()
            }
            defer { watchdog.cancel() }
            let response = try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
            try Task.checkCancellation()
            // A flight owns the first request's deadline;
            // even a handler that ignores cancellation must not persist a late success.
            if ContinuousClock.now >= deadline { throw CancellationError() }
            let entry = Entry(fingerprint: fp, expiry: now().timeIntervalSince1970 + 3600,
                              trace: request.traceId, response: response)
            // 暂时性失败只在本次在途请求间共享，后续重试应能再次执行。
            if [408, 429, 502, 503, 504].contains(response.status) { return entry }
            if response.status >= 400,
               let failure = try? MTJSONCoding.decoder().decode(MTEnvelope<MTJSON>.self, from: response.body),
               !failure.ok, failure.error?.retryable == true { return entry }
            // 业务副作用与该记录不共用事务：二者之间崩溃时不能承诺 exactly-once。
            try db.execute("INSERT OR REPLACE INTO replay VALUES (?,?,?,?,?,?,?)", [
                .text(key), .text(fp), .real(entry.expiry), .text(entry.trace), .int(Int64(response.status)),
                .text(response.contentType), .blob(response.body)])
            remember(entry, key)
            return entry
        }
        flights[key] = Flight(fingerprint: fp, deadline: deadline, task: task)
        return try await task.value
    }

    private func remember(_ entry: Entry, _ key: String) {
        // 热缓存最多 16 × 64 KiB；其余直接由持久库服务，不提前驱逐幂等记录。
        guard entry.response.body.count <= 65_536 else { return }
        if recent.count >= 16, let oldest = recent.min(by: { $0.value.expiry < $1.value.expiry }) {
            recent.removeValue(forKey: oldest.key)
        }
        recent[key] = entry
    }

    func close() {
        closed = true
        for flight in flights.values { flight.task.cancel() }
        db?.close(); db = nil; recent.removeAll()
    }
}

/// 共享 Network.framework 服务端。路由、监听和连接的状态统一受 queue 保护。
public final class HTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MacTheater.http")
    private let port: UInt16
    private let binding: Binding
    private let replayURL: URL?
    private let now: @Sendable () -> Date
    private var replay: ReplayStore?
    private var generation = UUID()
    private var listener: NWListener?
    private var startWaiter: CheckedContinuation<Void, any Error>?
    private var readyPort: UInt16?
    private var peers: [ObjectIdentifier: Peer] = [:]
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var drainDeadline: ContinuousClock.Instant?
    private var drainClosing = false
    private var drainID = UUID()
    private var routes: [Route] = []
    private var invalidRoutes = false
    private var source: (@Sendable (SSEWriter) -> Void)?
    private var health: @Sendable () -> MTHealth
    var boundPort: UInt16? { queue.sync { readyPort } }

    /// 创建服务但不监听；port 为 0 时由内核选端口。缺省幂等库随配置文件及服务端口隔离。
    public convenience init(port: UInt16, binding: Binding = .loopback, idempotencyStore: URL? = nil) {
        self.init(port: port, binding: binding, idempotencyStore: idempotencyStore, now: Date.init)
    }

    init(port: UInt16, binding: Binding = .loopback, idempotencyStore: URL?, now: @escaping @Sendable () -> Date) {
        self.now = now
        self.port = port
        self.binding = binding
        self.replayURL = idempotencyStore
        let began = ProcessInfo.processInfo.systemUptime
        health = {
            MTHealth(
                module: "M00", status: .ok, version: "0.1.0",
                uptimeSec: Int(ProcessInfo.processInfo.systemUptime - began), rssBytes: 0)
        }
    }

    /// 保留原三参方法（包括方法引用类型），整次请求默认从连接接纳起计时 2s。
    public func route(_ method: HTTPMethod, _ path: String, _ handler: @escaping HTTPHandler) {
        route(method, path, handlerTimeout: nil, handler)
    }

    /// 按 method、path 注册异步处理器。只有显式时限才在完整接收并校验请求之后重新计时。
    /// 重复路由或不在 (0, 120s] 内的时限会导致 start 抛错。
    public func route(_ method: HTTPMethod, _ path: String, handlerTimeout: Duration?,
                      _ handler: @escaping HTTPHandler) {
        queue.sync {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard handlerTimeout.map({ $0 > .zero && $0 <= .seconds(120) }) ?? true,
                  !routes.contains(where: { $0.method == method && $0.parts == parts }) else {
                invalidRoutes = true
                return
            }
            routes.append(Route(method: method, parts: parts, handlerTimeout: handlerTimeout, handler: handler))
        }
    }

    /// 注册 GET /v1/events 的订阅回调；只在响应头成功送出后调用。
    public func stream(_ handler: @escaping @Sendable (SSEWriter) -> Void) {
        queue.sync { source = handler }
    }

    /// 在回环监听器就绪后返回；非法配置或监听失败抛错，不降级到通配地址。
    public func start() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard drainWaiters.isEmpty, binding == .loopback, !invalidRoutes, listener == nil, startWaiter == nil, replayURL?.isFileURL != false else {
                    c.resume(throwing: MTError(code: .badRequest, message: "不支持的监听配置或重复路由"))
                    return
                }
                startWaiter = c
                listen(remaining: 3)
            }
        }
    }

    private func listen(remaining: Int) {
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(
                host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
            let l = try NWListener(using: parameters)
            listener = l
            l.newConnectionHandler = { [weak self, weak l] conn in
                guard let self, let l, self.listener === l else {
                    conn.cancel()
                    return
                }
                self.accept(conn)
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self, let l, self.listener === l else { return }
                switch state {
                case .ready:
                    guard let actual = l.port?.rawValue else {
                        self.shutdown(MTError(code: .internalError, message: "监听端口不可用")); return
                    }
                    self.readyPort = actual
                    let file = self.replayURL ?? MTConfigPath.fileURL.appendingPathExtension("http-\(actual).sqlite")
                    self.replay = ReplayStore(url: file, now: self.now)
                    self.startWaiter?.resume()
                    self.startWaiter = nil
                case .failed(let error), .waiting(let error): self.listenFailed(error, remaining: remaining)
                case .cancelled: self.shutdown(CancellationError())
                default: break
                }
            }
            l.start(queue: queue)
        } catch { listenFailed(error, remaining: remaining) }
    }

    private func listenFailed(_ error: Error, remaining: Int) {
        guard startWaiter != nil, remaining > 0, let nw = error as? NWError, nw == .posix(.EADDRINUSE) else {
            shutdown(error); return
        }
        listener?.newConnectionHandler = nil; listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil
        let token = generation
        queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [self] in
            guard generation == token, startWaiter != nil else { return }
            listen(remaining: remaining - 1)
        }
    }

    /// 停止接受连接，取消定时器、处理任务和 SSE，重复调用无副作用。
    public func stop() async {
        let store = queue.sync { let store = replay; shutdown(CancellationError()); return store }
        await store?.close()
    }

    // 仅在 queue 内调用。
    private func stopAccepting() {
        generation = UUID() // 同时失效旧的端口重试回调。
        listener?.newConnectionHandler = nil; listener?.stateUpdateHandler = nil
        listener?.cancel(); listener = nil; readyPort = nil
        startWaiter?.resume(throwing: CancellationError()); startWaiter = nil
    }

    private func discardPartialAndEventPeers() {
        for peer in Array(peers.values) where peer.writer != nil || (peer.task == nil && !peer.responding) {
            peers.removeValue(forKey: ObjectIdentifier(peer)); peer.cancel()
        }
    }

    /// Runtime 专用：停收，按调用者提供的单一截止时间等待在途响应（含幂等提交）。
    /// 重复调用加入同一轮，较晚的截止时间绝不延长现有预算。
    func stopGracefully(until deadline: ContinuousClock.Instant) async {
        await withCheckedContinuation { waiter in
            queue.async { [self] in
                let first = drainWaiters.isEmpty
                drainWaiters.append(waiter)
                if first { drainID = UUID(); stopAccepting() }
                if drainDeadline.map({ deadline < $0 }) ?? true {
                    drainDeadline = deadline
                    let id = drainID
                    Task { [weak self] in
                        try? await ContinuousClock().sleep(until: deadline)
                        guard let self else { return }
                        self.queue.async { self.expireDrain(id) }
                    }
                }
                if first { discardPartialAndEventPeers() }
                finishIfDrained()
            }
        }
    }

    // 以下三个方法只在 queue 内执行。写入回放在 HTTP send 前完成，send completion 才移除 peer。
    private func finishIfDrained() {
        guard !drainWaiters.isEmpty, peers.isEmpty, !drainClosing else { return }
        drainClosing = true
        let id = drainID
        guard let store = replay else { completeDrain(id); return }
        replay = nil
        Task { [self] in
            await store.close()
            queue.async { self.completeDrain(id) }
        }
    }

    private func expireDrain(_ id: UUID) {
        guard drainID == id, !drainWaiters.isEmpty else { return }
        for peer in peers.values { peer.cancel() }; peers.removeAll()
        if let store = replay { replay = nil; Task { await store.close() } }
        completeDrain(id)
    }

    private func completeDrain(_ id: UUID) {
        guard drainID == id else { return }
        let waiters = drainWaiters; drainWaiters.removeAll(); drainDeadline = nil; drainClosing = false
        for waiter in waiters { waiter.resume() }
    }

    /// 设置 health 快照提供方；处理请求时在网络队列外调用。
    public func setHealthProvider(_ provider: @escaping @Sendable () -> MTHealth) {
        queue.sync { health = provider }
    }

    private func shutdown(_ error: any Error) {
        generation = UUID()
        replay = nil
        listener?.newConnectionHandler = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        readyPort = nil
        startWaiter?.resume(throwing: error)
        startWaiter = nil
        for peer in peers.values { peer.cancel() }
        peers.removeAll()
        finishIfDrained()
    }

    private func accept(_ connection: NWConnection) {
        guard peers.count < 256 else {
            connection.cancel()
            return
        }
        let peer = Peer(connection)
        peers[ObjectIdentifier(peer)] = peer
        connection.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            switch state {
            case .failed, .cancelled: self.remove(peer)
            default: break
            }
        }
        connection.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self, weak peer] in
            guard let self, let peer else { return }
            // A timer event enqueued before rescheduling cannot expire the new deadline.
            guard ContinuousClock.now >= peer.requestDeadline else { return }
            if peer.responding { self.remove(peer) } else { self.fail(peer, .timeout, 408, "请求超时") }
        }
        peer.timer = timer
        peer.scheduleDeadline()
        timer.resume()
        receive(peer)
    }

    private func remove(_ peer: Peer) {
        peers.removeValue(forKey: ObjectIdentifier(peer))
        peer.cancel()
        finishIfDrained()
    }

    private func receive(_ peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
            [weak self, weak peer] data, _, eof, error in
            guard let self, let peer, !peer.responding, self.drainWaiters.isEmpty, self.peers[ObjectIdentifier(peer)] != nil else { return }
            guard error == nil else {
                self.remove(peer)
                return
            }
            if let data { peer.buffer.append(data) }
            if peer.head == nil {
                if let end = peer.buffer.range(of: Data("\r\n\r\n".utf8)) {
                    guard end.lowerBound <= 16_384, let head = RequestHead(peer.buffer[..<end.lowerBound])
                    else {
                        self.fail(peer, .badRequest, 400, "无效的 HTTP 请求头")
                        return
                    }
                    peer.head = head
                    if let id = head.headers["x-trace-id"], !id.isEmpty, id.utf8.count <= 128,
                        id.utf8.allSatisfy({ (33...126).contains($0) })
                    {
                        peer.trace = id
                    }
                    guard head.length <= 1_048_576 else {
                        self.fail(peer, .badRequest, 413, "请求正文超过上限")
                        return
                    }
                    peer.buffer = Data(peer.buffer[end.upperBound...])
                } else if peer.buffer.count > 16_384 {
                    self.fail(peer, .badRequest, 400, "请求头超过上限")
                    return
                }
            }
            if let head = peer.head, peer.buffer.count >= head.length {
                guard peer.buffer.count == head.length else {
                    self.fail(peer, .badRequest, 400, "请求长度不符")
                    return
                }
                self.dispatch(peer, head)
                return
            }
            if eof { self.remove(peer) } else { self.receive(peer) }
        }
    }

    private func dispatch(_ peer: Peer, _ head: RequestHead) {
        // Enforce the receive deadline even if the timer's queue callback is delayed.
        guard ContinuousClock.now < peer.requestDeadline else {
            fail(peer, .timeout, 408, "请求超时"); return
        }
        let handler: HTTPHandler
        let handlerTimeout: Duration?
        var query = head.query
        if head.method == .get, head.path == "/v1/health" {
            let provider = health
            handler = { _ in .json(provider()) }
            handlerTimeout = nil
        } else if head.method == .get, head.path == "/v1/events", let source {
            openStream(peer, source)
            return
        } else if let route = routes.first(where: {
            $0.method == head.method && $0.parameters(head.path) != nil
        }) {
            query.merge(route.parameters(head.path) ?? [:]) { _, path in path }
            handler = route.handler
            handlerTimeout = route.handlerTimeout
        } else {
            fail(peer, .notFound, 404, "路由不存在")
            return
        }
        let request = HTTPRequest(
            method: head.method, path: head.path, query: query,
            headers: head.headers, body: peer.buffer, traceId: peer.trace)
        peer.buffer = Data()
        let replayKey = head.method == .post && replay != nil ? head.headers["idempotency-key"] : nil
        if let key = replayKey, key.isEmpty || key.utf8.count > 256 || !key.utf8.allSatisfy({ (33...126).contains($0) }) {
            fail(peer, .badRequest, 400, "无效的幂等键"); return
        }
        if let handlerTimeout {
            peer.requestDeadline = ContinuousClock.now.advanced(by: handlerTimeout)
            peer.scheduleDeadline()
        }
        let handlerDeadline = peer.requestDeadline
        if let key = replayKey, let replay {
            peer.task = Task { [weak self, weak peer] in
                do {
                    let entry = try await replay.run(key: key, request: request, handler: handler, deadline: handlerDeadline) { [weak self, weak peer] firstDeadline in
                        guard let self, let peer else { return }
                        self.queue.async {
                            guard !peer.responding, self.peers[ObjectIdentifier(peer)] != nil,
                                  firstDeadline < peer.requestDeadline else { return }
                            peer.requestDeadline = firstDeadline
                            peer.scheduleDeadline()
                        }
                    }
                    guard let self, let peer else { return }
                    self.queue.async {
                        guard !peer.responding else { return }
                        peer.trace = entry.trace
                        self.respondToHandler(peer, entry.response)
                    }
                } catch {
                    guard let self, let peer else { return }
                    let conflict = ReplayStore.isConflict(error)
                    let limited = (error as? MTError)?.knownCode == .rateLimited
                    let timedOut = error is CancellationError
                    if !timedOut, !conflict, !limited {
                        let diagnostic = (error as? MTError)?.message ?? "非契约存储错误"
                        MTLog.error("http.replay.failed", ["reason": diagnostic])
                    }
                    self.queue.async {
                        if timedOut { self.fail(peer, .timeout, 408, "请求超时") }
                        else if conflict { self.fail(peer, .badRequest, 409, "幂等键已绑定不同请求") }
                        else if limited { self.fail(peer, .rateLimited, 429, "在途幂等请求已满") }
                        else { self.fail(peer, .internalError, 500, "幂等存储不可用") }
                    }
                }
            }
            return
        }
        peer.task = Task { [weak self, weak peer] in
            let result = await MTLog.$requestTraceId.withValue(request.traceId) { await handler(request) }
            guard let self, let peer else { return }
            self.queue.async { [self] in respondToHandler(peer, result) }
        }
    }

    private func respondToHandler(_ peer: Peer, _ response: HTTPResponse) {
        if ContinuousClock.now >= peer.requestDeadline {
            fail(peer, .timeout, 408, "请求超时")
        } else { respond(peer, response) }
    }

    private func fail(_ peer: Peer, _ code: MTErrorCode, _ status: Int, _ message: String) {
        let response = MTLog.$requestTraceId.withValue(peer.trace) {
            HTTPResponse.json(MTError(code: code, message: message), status: status)
        }
        respond(peer, response)
    }

    private func respond(_ peer: Peer, _ response: HTTPResponse) {
        guard !peer.responding, peers[ObjectIdentifier(peer)] != nil else { return }
        peer.responding = true
        peer.task?.cancel()
        peer.task = nil
        peer.requestDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        peer.scheduleDeadline()
        let status = HTTPURLResponse.localizedString(forStatusCode: response.status)
        var data = Data(
            "HTTP/1.1 \(response.status) \(status)\r\nContent-Type: \(response.contentType)\r\nContent-Length: \(response.body.count)\r\nX-Trace-Id: \(peer.trace)\r\nConnection: close\r\n\r\n"
                .utf8)
        data.append(response.body)
        peer.connection.send(
            content: data,
            completion: .contentProcessed { [weak self, weak peer] _ in
                if let self, let peer { self.remove(peer) }
            })
    }

    private func openStream(_ peer: Peer, _ source: @escaping @Sendable (SSEWriter) -> Void) {
        guard peers.values.lazy.filter({ $0.writer != nil }).count < 128 else {
            fail(peer, .rateLimited, 429, "事件连接已满")
            return
        }
        let writer = EventWriter(peer.connection)
        peer.writer = writer
        peer.responding = true
        let header =
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nX-Trace-Id: \(peer.trace)\r\n\r\n"
        peer.connection.send(
            content: Data(header.utf8),
            completion: .contentProcessed { [weak self, weak peer, weak writer] error in
                guard let self, let peer, let writer else { return }
                guard error == nil else {
                    self.remove(peer)
                    return
                }
                peer.timer?.setEventHandler { [weak writer] in
                    writer?.sendFrame(Data(": heartbeat\n\n".utf8))
                }
                peer.timer?.schedule(deadline: .now() + .seconds(15), repeating: .seconds(15))
                peer.task = Task { source(writer) }
                peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) {
                    [weak self, weak peer] _, _, _, _ in
                    if let self, let peer { self.remove(peer) }
                }
            })
    }
}
